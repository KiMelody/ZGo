import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show ValueListenable, kDebugMode, listEquals, mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';

import '../../i18n/lexicon.dart';
import '../../protocol/channel_client.dart';
import '../../protocol/conversation.dart';
import '../../protocol/conversation_quote.dart';
import '../../state/device_session.dart';
import '../../state/entitlement_poller.dart';
import '../../state/new_task_defaults.dart';
import '../../state/quota_reset.dart';
import '../../state/side_chat_registry.dart';
import '../extension_panels_page.dart';
import '../extensions/extension_status_sheet.dart';
import '../quota_reset_dialog.dart';
import '../slash_items.dart';
import '../theme.dart';
import '../ui_settings.dart';
import '../widgets/pressable.dart';
import '../widgets/sheet_scaffold.dart';
import 'activity_summary.dart';
import 'confirm_gate.dart';
import 'copy_mappings.dart';
import 'error_detail_sheet.dart';
import 'git_panel.dart';
import 'interaction_answer.dart';
import 'jump_to_bottom_button.dart';
import 'mention_sheet.dart';
import 'permission_options.dart';
import 'quote_chip_bar.dart';
import 'selection_quote_page.dart';
import 'side_chat_command.dart';
import 'side_chat_tab_bar.dart';
import 'status_pill_row.dart';
import 'subagent_feed.dart';
import 'timeline.dart';
import 'tool_row_semantics.dart';
import 'top_bounce_physics.dart';
import 'transcript_viewport.dart';
import 'turn_navigator.dart';
import 'workflow_card.dart';
import 'workflow_run_page.dart';

/// Test counter (task 11-19 chat-scroll wave 2): how many times the message
/// list recomputed its grouping. Unchanged row instances must reuse the
/// cached groups. Never read by production code.
@visibleForTesting
int debugGroupingComputations = 0;

/// Upper bound for the turn-navigator jump's one-frame cache widen (same
/// ceiling the anchor-compensation chain uses). Test seam: the give-up E2E
/// coverage lowers it so the probe radius cannot cover the whole session;
/// restore it after the test.
@visibleForTesting
double debugJumpMaxCacheExtent = 120000;

/// Fraction of `maxScrollExtent` at which the jump's proportional probe
/// lands: the target query's index over the query count, clamped to [0, 1]
/// (an empty directory probes at the top). The estimate only positions the
/// probe; the real landing is measured on the next frame — chat-conventions
/// §9.
@visibleForTesting
double queryJumpFraction(int queryIndex, int queryCount) {
  if (queryCount <= 0) return 0;
  return (queryIndex / queryCount).clamp(0.0, 1.0).toDouble();
}

/// Whether the restored-cache layout's REAL maxScrollExtent trims the
/// settled jump offset (design D2): a glide performed while the cache was
/// widened can park past the extent the restored list actually lays out,
/// leaving unpainted blank space below the content.
@visibleForTesting
bool shouldClampAfterRestore(double pixels, double maxScrollExtent) =>
    pixels > maxScrollExtent;

/// Native chat view for one task (session), backed by Conversation V4 over
/// the page-construction boundary [ChatPageHost] (ADR-0008 rule ii).
/// Draft mode (no [sessionId]): the first message issues `createSession`
/// with the draft model/mode/thought config.
///
/// [ChatRouteObserverScope] carries the app-level [RouteObserver] this page
/// registers with (task 11-08 session restore). Absent (e.g. a bare test
/// harness) the page simply skips RouteAware registration — everything else
/// behaves exactly as before.
class ChatRouteObserverScope extends InheritedWidget {
  const ChatRouteObserverScope({
    super.key,
    required this.observer,
    required super.child,
  });

  final RouteObserver<PageRoute<dynamic>> observer;

  static RouteObserver<PageRoute<dynamic>>? maybeOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<ChatRouteObserverScope>()
          ?.observer;

  @override
  bool updateShouldNotify(ChatRouteObserverScope oldWidget) =>
      observer != oldWidget.observer;
}

/// Tab-switch seam of the side-chat container (task 11-11-btw-side-chat).
/// Holds just the active tab; the visual strip (step B2) drives it, and the
/// tab LIST is never owned here: the state layer's registry answers it
/// through [ChatPageHost.sideChatTabs].
///
/// Switching is one assignment plus a notify: the host page rebuilds and
/// hands every child its new `isActive`; the deactivated slot turns offstage
/// and its ExcludeFocus drops the composer focus (M0-b G1).
///
/// Production pages pass no controller — the host page owns one and the
/// in-page strip is its only driver. Tests inject one to switch directly.
class ChatTabsController extends ChangeNotifier {
  String? _activeId;

  /// Session id of the tab on screen; null = the main (parent) tab.
  String? get activeId => _activeId;

  /// Switches to the tab [sessionId] (the parent session id selects the
  /// main tab). No-op when it is already active.
  void activate(String sessionId) {
    if (_activeId == sessionId) return;
    _activeId = sessionId;
    notifyListeners();
  }
}

class ChatPage extends StatefulWidget {
  final ChatPageHost host;
  final String? sessionId;
  final String title;
  final ThemeController? theme;

  /// Dual-pane desktop layout: embedded in the right pane, so no back
  /// button in the app bar (there is no route to pop inside the pane).
  final bool embedded;

  /// Tab-child mode (design 11-11-btw-side-chat §4): this page is one child
  /// of a host ChatPage's tab container, not a route of its own.
  ///
  /// NOT a synonym for [embedded] — the M0-b spike proved the differences:
  /// - the app bar (theme cycle / 更多 menu) is gone entirely;
  /// - the page must never pop the route itself (the host owns the tab);
  /// - RouteAware registration is skipped (the host route already has an
  ///   owner; a second subscriber would steal `didPopNext`);
  /// - re-pointing the single bridge on a host notify is gated by
  ///   [isActive] (every child shares the host route, so `isCurrent` is
  ///   true for hidden tabs too — a hidden tab used to steal the bridge);
  /// - `sendViewState` rides the active tab only (D10).
  final bool chromeless;

  /// Whether this tab is the one on screen. Meaningful for [chromeless]
  /// pages only — a standalone page is always active. The host container
  /// flips it as the user switches tabs.
  final bool isActive;

  /// Step-B1 switch seam (the visual strip is B2): the same switch the strip
  /// will drive, plus the tab list the container renders from.
  final ChatTabsController? tabsController;

  /// Fired by a chromeless tab when its session is authoritatively gone
  /// (subscribe refused with `sessionNotFound`). The host container answers
  /// by tearing the tab down and pruning the manifest — design §3's
  /// subscription-failure self-heal. Null for every other page shape.
  final VoidCallback? onSideChatUnavailable;

  /// Pre-fill the composer (e.g. a slash command picked on the list page).
  final String? initialComposerText;

  /// Optional workspace chip shown next to the task title (chat
  /// second header row).
  final String? workspaceLabel;

  /// The workspace this DRAFT page was opened in (ignored for existing
  /// sessions). The first send asks the gateway to re-point the bridge here
  /// when a reconnect moved it elsewhere; null keeps the legacy behavior
  /// (create in whatever workspace is active).
  final String? draftWorkspacePath;

  /// Pinned state of the opened task (from the list entry) so the 更多 menu
  /// can show 置顶任务 / 取消置顶任务 like the web and toggle it.
  final bool initialPinned;

  /// Opens the plan-usage page (quota warning banner / pill action). Left
  /// null where no usage route exists; the banner then shows the model
  /// switch only.
  final VoidCallback? onOpenUsage;

  /// Off-peak host for the queue-position system card (D2/OQ1): when this
  /// session is bound to an off-peak task reporting `queuePosition > 0`,
  /// the chat renders the official `#N in queue` card. Null hides it
  /// (draft pages, pages opened without an off-peak surface).
  final OffPeakHost? offPeakHost;

  /// Opens the off-peak tasks page from the card's action (design D2). The
  /// action only renders when provided (official `a=!!t`) — the
  /// bound-presentation decision adds no in-chat creation entry.
  final VoidCallback? onOpenOffPeak;

  /// Terminal-footer confirm window (F): a turnHeader going terminal must
  /// hold this long before the phase pill and feedback row render — bridge
  /// replays flip a live turn terminal for a few seconds. Injectable so
  /// tests can shrink it.
  final Duration turnFooterConfirmWindow;

  /// Subagent regression hysteresis (E): a running report within this
  /// window of an observed terminal keeps the terminal display. Injectable
  /// so tests can shrink it.
  final Duration subagentHysteresis;

  const ChatPage({
    super.key,
    required this.host,
    this.sessionId,
    required this.title,
    this.theme,
    this.embedded = false,
    this.chromeless = false,
    this.isActive = true,
    this.tabsController,
    this.onSideChatUnavailable,
    this.initialComposerText,
    this.workspaceLabel,
    this.draftWorkspacePath,
    this.initialPinned = false,
    this.onOpenUsage,
    this.offPeakHost,
    this.onOpenOffPeak,
    this.turnFooterConfirmWindow = const Duration(seconds: 3),
    this.subagentHysteresis = const Duration(seconds: 15),
  });

  @override
  State<ChatPage> createState() => _ChatPageState();
}

/// Direct-ask dialog for the side-chat entry (D2). Stateful so it owns its
/// [TextEditingController]: the flow pops the dialog before the command
/// round-trip, and the exit transition keeps rebuilding the field — a
/// controller disposed at pop time would be used after disposal.
class _AskSideChatDialog extends StatefulWidget {
  const _AskSideChatDialog({
    required this.title,
    required this.hint,
    required this.cancelCopy,
    required this.confirmCopy,
  });

  final String title;
  final String hint;
  final String cancelCopy;
  final String confirmCopy;

  @override
  State<_AskSideChatDialog> createState() => _AskSideChatDialogState();
}

class _AskSideChatDialogState extends State<_AskSideChatDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.pop(context, _controller.text);

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        minLines: 1,
        maxLines: 5,
        textInputAction: TextInputAction.send,
        decoration: InputDecoration(hintText: widget.hint),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(widget.cancelCopy),
        ),
        FilledButton(onPressed: _submit, child: Text(widget.confirmCopy)),
      ],
    );
  }
}

class _PendingFile {
  final String fileName;
  final String mime;
  final Uint8List bytes;

  /// Upload id of the in-flight `attachmentPut` for this file (design 3.2),
  /// reported by `onBegin`; null before the begin call succeeds and once it
  /// returns. Removal aborts an upload only while this is set.
  String? uploadId;

  _PendingFile(this.fileName, this.mime, this.bytes);
}

/// The most recent optimistic model/thought switch (design 10-01): kept so
/// a bridge-lost switch can be auto-retried ONCE when the authoritative
/// frame overrides it. A new switch replaces the stored one; [retried]
/// guards against retry loops.
class _LastSwitch {
  _LastSwitch(this.sid, this.provider, this.model, this.thought, this.patch);

  final String sid;
  final String provider;
  final String model;
  final String thought;

  /// Re-lands the optimistic patch (the sheet's captured closure — merges
  /// onto whatever config is current at call time).
  final void Function() patch;
  final DateTime at = clock.now();
  bool retried = false;
}

/// The two quota-warning families the chat banner renders. The dismissal
/// memory is keyed on this: a kind switch is a fresh prompt, a same-kind
/// snapshot stays closed (PRD R3).
enum _QuotaWarningKind { exhausted, expired }

class _ChatPageState extends State<ChatPage> with RouteAware {
  ChatHandle? _handle;
  final _inputController = TextEditingController();
  final _scrollController = ScrollController();

  /// Workspace file-preview plumbing (markdown images, entry dispatch) —
  /// one per page so the image cache spans the whole session view. The rows
  /// callback feeds the L2 relative-link bases (design 11-09); it reads the
  /// LIVE state, so a preview opened later sees the rows the link came from.
  late final _preview =
      ChatPreview(widget.host, contextRows: () => _state?.rows ?? const []);

  /// Workspace Git view shared by the change pill (D2), the message change
  /// capsule (D3), the review panel (D4) and the write flows (D5) — one read
  /// chain, one notify. Inert when the page has no workspace.
  late final GitWorkspaceController _git = GitWorkspaceController(
    widget.host.git,
    widget.host.workspacePath ?? '',
  );

  /// Visibility and destroy window of the activity pill, owned by the page:
  /// the pills row is lazy list content, rebuilt whenever it leaves and
  /// re-enters the list's layout cache, which would restart the window
  /// (design §3 and §5).
  late final BackgroundActivityGate _activityGate =
      BackgroundActivityGate(window: widget.turnFooterConfirmWindow);

  /// Local read watermark of the completed-activity summary (R4, design
  /// 11-24 §5.2): the completed-activity count the user has seen. The
  /// desktop has no dismiss RPC — it rewrites `activitySummaryDismissed`
  /// when a new user message lands, so the page tracks the rest locally.
  /// [_dismissedSummaryAt] mirrors the last `at` value seen.
  int _dismissedCompletedCount = 0;
  Object? _dismissedSummaryAt;

  /// Read record of failed and stopped ended activities
  /// (activity-ended-rows §3): opening the management sheet marks the
  /// current ones seen, a new desktop baseline clears it. In memory only.
  final _endedMemory = EndedActivityMemory();

  /// Page-level navigation callbacks handed to the timeline and the
  /// status-strip widgets (ADR-0008 rule ii): fork / side-chat / subagent
  /// drill-in. The two flows live on this page so the pushed pages reuse
  /// the same host, workspace chip and theme; inner rows only hold the
  /// callbacks.
  late final ChatPageActions _actions = ChatPageActions(
    fork: _forkToNewSession,
    askInSideChat: _startSelectionSideChat,
    openSubagent: (context, feed,
            {required childSessionId,
            title,
            subagentType,
            workId,
            parentSessionId,
            running = false,
            confirmWindow,
            stopControl}) =>
        openSubagentDetail(
      context,
      widget.host,
      feed: feed,
      childSessionId: childSessionId,
      title: title,
      subagentType: subagentType,
      workId: workId,
      parentSessionId: parentSessionId,
      running: running,
      confirmWindow: confirmWindow,
      stopControl: stopControl,
    ),
    openWorkflowRun: (context, {
      required runId,
      display,
      title,
      workStartedAt,
      workEndedAt,
    }) {
      final state = _state;
      if (state == null) return;
      Navigator.of(context).push(
        zRoute(
          (_) => WorkflowRunPage(
            state: state,
            runId: runId,
            display: display,
            title: title,
            workStartedAt: workStartedAt,
            workEndedAt: workEndedAt,
            conversation: widget.host,
            sessionId: _sessionId,
            loadAvailableModels: _loadWorkflowModels,
          ),
        ),
      );
    },
    quote: _openSelectionQuote,
    quoteEntryAllowed: () => widget.host.selectionQuoteEntryEnabled,
  );

  /// Subagent-model candidates for the workflow settings sheet (R1):
  /// enabled providers from the model catalog, flattened to
  /// `provider/model` values. Loaded lazily by the settings sheet (an
  /// async callback keeps the synchronous page-push seam intact); an empty
  /// or failing catalog falls back to manual input in the sheet.
  Future<List<String>> _loadWorkflowModels() async {
    final catalog = await widget.host.modelProviderCatalog();
    return [
      for (final provider in catalog)
        for (final model in (provider['models'] as List? ?? const []))
          if (model is Map)
            '${provider['id'] ?? provider['name'] ?? ''}/'
                '${model['id'] ?? model['modelId'] ?? ''}'
          else if (model != null)
            '${provider['id'] ?? provider['name'] ?? ''}/$model',
    ];
  }

  /// Marks the message list subtree for the history anchor-compensation
  /// measurements (see [_measureAnchor] / [_compensateAnchor]).
  final GlobalKey _listKey = GlobalKey();
  String? _sessionId;

  /// Root commandId of a send suspended pending ledger reconciliation
  /// (task 11-13). Non-null means the suspension chip owns the send slot
  /// and the entire composer input is locked (a second send must never
  /// happen while the ledger owns the retry).
  String? _suspendedSendId;

  /// Session the suspended command was addressed to — outcomes of another
  /// session (or a page that has since switched tabs) must not clear it.
  String? _suspendedSessionId;

  /// Lazy outcome subscription: only pages that actually suspend a send
  /// pay for it, and the subscription starts before the RPC so a fast
  /// terminal settlement cannot be missed.
  StreamSubscription<CommandLedgerOutcome>? _commandOutcomeSub;

  /// Chip backstop (ledger TTL is 2min): covers a gate-close handoff and the
  /// extreme "outcome before subscription" race — the chip can never stick.
  static const Duration _suspendFallbackDelay = Duration(minutes: 2, seconds: 5);
  Timer? _suspendFallback;

  /// Composer-draft persistence key: the session once created, else a
  /// workspace-scoped placeholder that dies with the first successful
  /// send (design 10-20). Follows [_sessionId] live so a draft page that
  /// fails its follow-up send after createSession keeps its text under
  /// the new key.
  String get _draftKey =>
      _sessionId ?? 'draft.${widget.host.chatWorkspaceId ?? ''}';

  /// Debounce for draft writes (500ms): the only reliable persistence
  /// window on mobile is during editing — an OS kill fires no lifecycle
  /// callback, so saves cannot wait for dispose.
  Timer? _draftPersistTimer;

  /// Subscribe failure to render in the pre-list banner — already
  /// CLASSIFIED at catch time (R6, 11-07): a known shape becomes plain copy,
  /// an unknown one keeps the raw text. Never recomputed at render time
  /// (same rule as B-06's queue-failure chain).
  String? _error;
  bool _sending = false;

  /// Kicked-overlay takeover (R2/R3): `connect()` clears `kicked` as its
  /// first act, so the overlay rides these flags as well to stay up for the
  /// whole reconnect. [takeoverFailed] keeps the overlay (with the generic
  /// error line and a live retry button) after a failed attempt.
  bool _takeoverInFlight = false;
  bool _takeoverFailed = false;

  /// True while the `/side` `/btw` interception is creating its side chat
  /// (R2, design §5). Debounces a double submit; the composer stays usable
  /// otherwise (the send button keeps its normal shape, unlike [_sending]).
  bool _creatingSideChat = false;

  /// The task row's `lastError` meta of [_sessionId] (task 11-08-error-
  /// detail): the errored-turn preview line and the start-failed card's
  /// real message, both backed by the same sheet.
  ///
  /// Cached rather than read in the list build because the value rides the
  /// task directory (host notifications), while the list listens to the
  /// conversation state — [_syncLastError] bridges the two and rebuilds
  /// only on an actual change (the overview / index tail notify often).
  Map<String, dynamic>? _lastError;

  /// Observed turn phase of the active handle: the turn-terminal overview
  /// refresh (design 11-01 §2) fires on the running→terminal edge, seeded
  /// from the first snapshot so a page opened mid-turn still sees it.
  bool _turnWasRunning = false;

  /// Off-peak queue-position card (D2): the bound task's live queue
  /// position (`>0` renders the card) and its title (empty → the official
  /// `chatCreated.defaultTitle`). Null position = no card. Fetched once
  /// per page open (OQ2: enter-time pull, no polling).
  int? _offPeakQueuePosition;
  String? _offPeakTaskTitle;

  /// Orphan recovery (task 11-08 session restore): true while
  /// `resumeSessionOnReturn` is in flight — drives the light
  /// 「正在恢复会话…」banner AND blocks sends (zero RPC; the user re-taps
  /// once the banner clears — queueing was explicitly rejected).
  bool _restoring = false;

  /// The classified recovery failure (already localized) — rendered in the
  /// same pre-list slot as [_error]; cleared when a resume starts.
  String? _resumeError;

  /// Re-entrancy guard of the historyFirst recovery retry (task 11-24 R2):
  /// while the forced re-subscribe is in flight the banner's retry tap is
  /// swallowed, so a double tap cannot open two subscriptions for one
  /// session.
  bool _recoveringRuntime = false;

  /// Re-entrancy guard of 「重启任务」 (task 11-24 R4): true from the tap
  /// until the restart + forced re-subscribe settles; the menu entry stays
  /// visible but disabled, showing the 「正在重启任务…」 copy.
  bool _restartingRuntime = false;

  /// The route this page lives on, captured in [didChangeDependencies] so
  /// the app-level [ChatRouteObserverScope] can (un)subscribe this State as
  /// RouteAware.
  ModalRoute<dynamic>? _route;
  RouteObserver<PageRoute<dynamic>>? _routeObserver;

  /// The latest optimistic model/thought switch the config sheet issued
  /// (design 10-01) — the raw material for the one-shot bridge-lost retry
  /// in [_onConfigMaybeReverted]. Null until a sheet switch happens.
  _LastSwitch? _lastSwitch;

  /// Session ids that already got the one-shot Start-plan auto switch
  /// (design 10-24 §4, PRD §6). A successful switch stops matching the
  /// trigger on its own (the provider is no longer a Start plan); this
  /// marker exists for the failure case, where the trigger would otherwise
  /// fire again on every entitlement refresh. Once marked, the banner and
  /// the manual sheet remain the recovery path.
  final Set<String> _autoSwitched = {};

  /// Entitled `account:*` provider ids read alongside the last entitlement
  /// snapshot (design 10-24 §2). Null = not read yet or the provider
  /// settings view was unreachable — [StartPlanAutoSwitch.evaluate] then
  /// declines to judge.
  Set<String>? _entitledProviderIds;

  /// The history-load viewport (task 10-29-transcript-viewport): page-load
  /// decisions (entry gate, identity guard, DRAG HOLD parking, prepend
  /// commit, chain generation), the four triggers, the anchor measurement +
  /// frozen-frame veil + landing compensation, the re-entry gate and the
  /// layout-cache pre-widen all live in the module. This page keeps the
  /// ListView shell, the streaming follow, the jump-to-bottom button, the
  /// keyboard shrink-follow and the turn navigator; it only toasts the
  /// typed outcomes and reads the read-only gates.
  late final TranscriptViewport _viewport = TranscriptViewport(
    fetch: _fetchOlderRows,
    currentState: () => _state,
    currentSessionId: () => _sessionId,
    isStickToBottom: () => _stickToBottom,
    listBottomPadding: _listPadding.bottom,
    trailingExtent: _pillTailExtent,
    onToast: _onHistoryToast,
    // Every old post-frame callback started with `if (!mounted) return` —
    // the seam carries that guard so the viewport's frame callbacks keep
    // the exact old semantics.
    postFrame: (callback) => WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) callback();
    }),
  );

  /// The conversationRowsRangeV4 RPC behind [TranscriptViewport].
  Future<dynamic> _fetchOlderRows(
    String sessionId, {
    int? beforeRowId,
    int limit = 60,
  }) =>
      widget.host.conversationCommands.rowsRange(
        sessionId,
        beforeRowId: beforeRowId,
        limit: limit,
      );

  /// Toast reactions to the viewport's typed outcomes — i18n/UX stay here.
  void _onHistoryToast(HistoryToastStep step) {
    if (!mounted) return;
    switch (step) {
      case HistoryStale():
        _toast(tr(context, 'chat.loadOlder.stale'));
      case HistoryNoOlder():
        _toast(tr(context, 'chat.noOlder'));
      case HistoryFailed(:final error):
        _toast(trP(context, 'chat.loadOlder.failed', ['$error']));
    }
  }

  /// Turn navigator directory (design §2.1 / D5): ascending rowIds of the
  /// real user queries in the loaded window. The state listener recomputes
  /// the projection on every notification; the value-equality gate in
  /// [_refreshQueryDirectory] keeps an unchanged directory from replacing
  /// the list instance (streaming text deltas stay free, PRD AC: the cell
  /// list does not recompute on text deltas).
  List<int> _queryRowIds = const [];

  /// Turn navigator highlight: the query at the viewport top, computed on
  /// scroll ([_updateActiveQueryIndex]). A ValueNotifier so a highlight
  /// change repaints only the strip, never the page.
  final ValueNotifier<int?> _activeQueryIndex = ValueNotifier(null);

  /// Per-group render keys for the highlight pass (task 11-19 step 4): the
  /// item builder hands every [ChatTurnGroup] its own [GlobalKey] (mounted on
  /// the group's build root), so the highlight reads the query groups' boxes
  /// directly — one registry lookup per query — instead of a full
  /// `visitChildElements` walk every scroll frame. The keys carry no state;
  /// the page clears the registry on dispose (the elements are gone with the
  /// page). The `turn-…` ValueKey contract on ChatTurnGroup is untouched.
  final Map<int, GlobalKey> _turnGroupKeys = {};

  /// Grouping memo (task 11-19 chat-scroll wave 2 step 3). [state] notifies
  /// on every wire frame — including frames that only touch config / queue /
  /// control — so the full scan + repair + partition used to run each time.
  /// [_groupedRowRefs] is a shallow copy of the row instances the cached
  /// [_groupedRows] was derived from (the state's own list is mutated in
  /// place by delta application, so it cannot serve as its own snapshot).
  /// Rows are immutable by contract (chat-conventions §9), so reference
  /// equality means the same input; the scan walks tail-first because
  /// deltas land at the tail.
  List<Map<String, dynamic>>? _groupedRowRefs;
  List<List<Map<String, dynamic>>> _groupedRows = const [];

  /// Identical [ChatTurnGroup] instances by first rowId, handed back to the
  /// ListView for unchanged groups — Flutter's `identical` widget shortcut
  /// then skips the group's update entirely ([ChatTurnGroup.sameInputs] is
  /// the gate). Cleared whenever the non-row state the group subtree reads
  /// changes (see [_syncGroupWidgetCache]).
  final Map<int, ChatTurnGroup> _groupWidgetCache = {};
  String? _groupWidgetCacheSession;
  bool? _groupWidgetCacheRunning;
  bool? _groupWidgetCacheSawRowActions;
  WorkflowRuns? _groupWidgetCacheWorkflowRuns;
  bool _groupWidgetCacheWorkflowSensitive = false;

  /// True while the keyboard occupies the viewport (IME inset past the
  /// 100/80 hysteresis band, R2 10-16). Flipped by [_KeyboardProbe] —
  /// ChatPage.build must never read the inset itself (2026-09-20 掉帧红线,
  /// chat-conventions §8.2). Consumed by the leaf slots that fold the
  /// keyboard-occupied viewport: the second header row and the pre-list
  /// banner run. Portrait heights never trip the `short` (<480) check while
  /// the IME shrinks the body to roughly that territory, so the keyboard
  /// needs its own equivalently-collapsed layout.
  final ValueNotifier<bool> _imeOccupied = ValueNotifier(false);

  /// Turn navigator expanded-overlay handle (design §3.1): the page pushes
  /// "the list scrolled" into the component via
  /// [TurnNavigatorState.collapse] from the scroll hook ([_onListScroll]).
  /// Expanded state and its animation live inside the component — never
  /// here; the component does not import the page.
  final GlobalKey<TurnNavigatorState> _turnNavigatorKey =
      GlobalKey<TurnNavigatorState>();

  /// [RepaintBoundary] around the list — the frozen-frame capture source,
  /// injected into the viewport through [TranscriptViewport.attach] and
  /// mounted by [TranscriptVeil].
  final GlobalKey _freezeKey = GlobalKey();

  /// Handle on the transcript's pill tail item — the layout-measured height
  /// behind [_pillTailExtent].
  final GlobalKey _pillTailKey = GlobalKey(debugLabel: 'pill-tail');

  /// Pill-tail height seen by the last metrics pass — primer for the
  /// tail-growth follow in [_onListMetrics].
  double _lastTailExtent = 0;

  /// Temporary oversize cacheExtent for the turn-navigator jump (task
  /// 10-14; null = platform default). The target turn may sit outside the
  /// ~250px layout cache, so the cache widens for a frame, the landing is
  /// MEASURED (never estimated — chat-conventions §9), and the extent is
  /// restored. The prepend chain's own widen lives in the viewport
  /// ([TranscriptViewport.anchorCacheExtent]); the two never hold at once,
  /// so build reads `viewport.anchorCacheExtent ?? _jumpCacheExtent`.
  double? _jumpCacheExtent;

  /// In-flight turn-navigator jump state: the tapped query's index in the
  /// directory and the pre-jump scroll offset, kept in State so the
  /// proportional probe (hop 1) and the give-up fallback (hop 2) still see
  /// them across up to three frames. Overlapping jumps overwrite these —
  /// accepted race, see design D1.
  int _jumpQueryIndex = 0;
  double _jumpOriginPixels = 0;

  /// Pinned state when the navigator jump started: a give-up undoes the
  /// jump, the pin it detached included.
  bool _jumpOriginStick = false;
  bool _showSlash = false;

  /// @-mention picker state (see _maybeOpenMentionPicker).
  bool _mentionOpen = false;
  int _mentionTriggerEnd = 0;
  bool get _mentionEnabled => true;
  String? _progress;
  final List<_PendingFile> _pendingFiles = [];

  /// Pending selection quotes of the NEXT send (task 11-13-quote-comment-lite
  /// R1). In-memory for the composer's lifetime only: cleared after a sent
  /// message, on session/tab switches; retained on failure/queue/suspension.
  final List<ConversationQuote> _quotes = [];

  /// Dismissed workspace-hook review prompts, keyed `sessionId:bundleDigest`
  /// (R4, design 11-24 §4) — memory only; a restart surfaces the prompt
  /// again.
  final Set<String> _dismissedHookReviews = {};

  /// Set once the desktop rejected a `requestWorkspaceHookReview` from this
  /// page: the composer entry stays hidden for the rest of the session.
  bool _hookReviewRequestRejected = false;
  double? _uploadProgress;
  WorkspacePrep? _prep;
  List<SkillEntry> _skills = [];
  bool _skillsLoading = false;

  /// Subagent catalog (`subagents.list`), feeding the `/` capability list as
  /// `@name` entries (official slash panel merges commands/skills/subagents).
  List<Map<String, dynamic>> _subagents = const [];

  /// Draft-mode (no session yet) model/mode/thought selection, passed as
  /// `config` to createSession on first send.
  final Map<String, String> _draftConfig = {};

  /// Keys the user picked explicitly in the config sheet (`onDraftChange`).
  /// They skip sanitizeNewTaskConfig's silent "follow the desktop" drop,
  /// while the initState seeds from the global UiSettings defaults keep it
  /// (PRD model-value-split §3).
  final Set<String> _draftExplicit = {};

  /// Whether to keep the view pinned to the newest message. Starts true so
  /// opening the chat lands at the bottom; the user scrolling up unpins it.
  bool _stickToBottom = true;

  /// List viewport dimension seen by the last metrics pass — primer for the
  /// keyboard shrink-follow ([_onListMetrics]); null until the first
  /// [ScrollMetricsNotification] arrives.
  double? _lastViewportDim;

  /// Set right after a shrink-follow jump: the jump used the max extent the
  /// layout had at that instant, and SliverList then settles the freshly
  /// revealed bottom rows and revises the extent (visible when the inset
  /// lands in one step — split screen, keyboard shortcuts — instead of
  /// animating frame by frame). The next metrics notification earns one
  /// catch-up jump so a pinned view really sits on the newest row.
  bool _pinCatchUpPending = false;

  /// Content bottom seen by the last scroll-follow pass; null until the
  /// initial snapshot is positioned.
  double? _lastContentBottom;

  /// Starts from [ChatPage.initialPinned]; flips when the 更多 pin toggle runs.
  bool _pinned = false;

  /// Plan-quota snapshot for the composer pill / warning banner. Fetched
  /// once per page open through the session-wide poller (staleness cached
  /// on the gateway side, no background timer); absence just hides the
  /// pill — quota problems never surface as chat errors.
  EntitlementView? _entitlement;

  /// Warning kinds the user closed in this page instance (PRD R2/R3): a
  /// closed warning stays hidden while its kind holds; an exhausted ↔
  /// expired switch counts as a new prompt. Only an ok snapshot that raises
  /// no warning clears the memory — a notConfigured/error refresh must not
  /// resurrect a closed banner.
  final Set<_QuotaWarningKind> _dismissedQuotaWarnings = {};

  /// Provider last seen by the banner's narrow config listener. Seeded when
  /// a handle binds and compared on every state notify, so streaming token
  /// frames cost one string compare and never rebuild the page (PRD R4).
  String? _observedQuotaProvider;

  /// Shared child-session subscription pool + subagent terminal hysteresis
  /// (Agent tile expansion / running works-bar entries / goal-panel tiles).
  late final SubagentFeed _feed = SubagentFeed(
    conversation: widget.host,
    regressionHysteresis: widget.subagentHysteresis,
  );

  /// Inline edit-resend (D1, official 09 shoot): rowId (stringified) of the
  /// user message currently edited in place; null = no editing. The card
  /// replaces the bubble inside its turn group; send/cancel converge here
  /// ([_sendUserEdit]) so bubbles hold no gateway commands.
  final ValueNotifier<String?> _editingRowId = ValueNotifier(null);

  ConversationState? get _state => _handle?.state;

  /// Same collaboration-mode reading as the composer chip's `_modeValue`
  /// (draft config first, then the live session's config). Feeds the
  /// permission card's full-access selector gate (R1 design 1.3).
  String get _interactionMode => _sessionId == null
      ? (_draftConfig['mode'] ?? 'build')
      : (_state?.currentMode ?? 'build');

  /// Side-chat tabs of this page's session, mirrored from the host
  /// registry on relevant notifies (step B1's container renders from it).
  /// Empty for chromeless tabs and drafts — only the host page owns tabs.
  List<SideChatTab> _sideTabs = const [];

  /// Tab switch state. Production pages pass no controller (the strip is
  /// in-page chrome), so the host page owns one; tests inject a controller
  /// to drive switches directly. Created lazily in [initState] (only the
  /// non-chromeless host page ever needs it) and disposed with the page
  /// when owned.
  ChatTabsController? _ownTabs;

  ChatTabsController get _tabs =>
      widget.tabsController ?? (_ownTabs ??= ChatTabsController());

  /// Whether this page speaks for the desk's mobile-view badge (D10). A
  /// standalone page always does; a chromeless tab only while it is the tab
  /// on screen — a background tab must neither claim the badge nor clear it.
  /// Claim-only: the clear on teardown belongs to the host page ([dispose]),
  /// never to a chromeless tab.
  bool get _ownsViewState => !widget.chromeless || widget.isActive;

  /// Cross-terminal deletion tombstone (task 10-06 chat tombstone): the
  /// desktop's sessions-index dropped this session id — another terminal
  /// deleted the session. The page stays READ-ONLY (the user may still
  /// copy content out): banner + disabled send, no pop, no data clearing.
  bool get _tombstoned {
    final id = _sessionId;
    return id != null && widget.host.isSessionDeleted(id);
  }

  /// Authoritative subscribe refusal (10-11 sessionNotFound terminal):
  /// the desktop's subscribe channel answered fault.subscribe.
  /// sessionNotFound for this session — it is neither active nor
  /// persisted, so the subscription is terminally failed. Same read-only
  /// page form as [_tombstoned] (banner + disabled send, no pop), but
  /// epistemically authoritative: the channel REJECTED the session where
  /// the tombstone only INFERS a deletion from index diffs. When both
  /// hold, this one takes the banner (authority over inference).
  bool get _sessionMissing {
    final id = _sessionId;
    return id != null && widget.host.isSessionMissing(id);
  }

  @override
  void initState() {
    super.initState();
    _sessionId = widget.sessionId;
    _pinned = widget.initialPinned;
    if (_sessionId == null) {
      // Draft mode: seed the model/mode/thought picks with the global
      // new-task defaults (UiSettings; empty = follow desktop, not seeded).
      // Read WITHOUT registering a dependency — dependOnInheritedWidgetOf
      // ExactType is illegal in initState, getInheritedWidgetOfExactType
      // is the dependency-free lookup.
      final ui = context
          .getInheritedWidgetOfExactType<UiSettingsProvider>()
          ?.settings;
      if (ui != null) {
        if (ui.newTaskMode.isNotEmpty) _draftConfig['mode'] = ui.newTaskMode;
        if (ui.newTaskModel.isNotEmpty) {
          _draftConfig['model'] = ui.newTaskModel;
        }
        if (ui.newTaskThought.isNotEmpty) {
          _draftConfig['thought'] = ui.newTaskThought;
        }
      }
    }
    final initial = widget.initialComposerText;
    if (initial != null && initial.isNotEmpty) {
      _inputController.text = initial;
    } else {
      // Composer-draft restore (design 10-20): list-page prefills win over
      // a stored draft; the store degrades to a no-op when empty.
      unawaited(_restoreDraft());
    }
    _scrollController.addListener(_onScroll);
    _viewport.attach(
      controller: _scrollController,
      listKey: _listKey,
      freezeKey: _freezeKey,
    );
    // Orphan detection (11-08): a revoke bumps the generation and notifies
    // the host — nothing else tells a preserved page its subscription died.
    widget.host.addListener(_onHostChanged);
    if (_sessionId != null) {
      _subscribe();
      unawaited(_loadOffPeakQueue());
      // Tab recovery (R8/AC9, step B1): only the host page restores — a
      // chromeless tab is itself a restored child. Fire-and-forget; the
      // page re-reads the registry when the contract answers.
      unawaited(_restoreSideChats());
      // Seed the mirror before the first build so a warm registry (a
      // second page entry in the same run) renders without a frame of
      // main-tab-only chrome.
      if (!widget.chromeless) {
        _sideTabs = widget.host.sideChatTabs(_sessionId!);
      }
      // Seed WITHOUT setState: the first build has not run yet, so the value
      // is simply present for it (task 11-08-error-detail).
      _lastError = widget.host.taskLastError(_sessionId!);
    }
    // The lastError meta rides the task directory (relay overview / live
    // index refreshes notify the host), not the conversation state — the
    // chat list listens to the latter. One host listener keeps the cached
    // preview/detail current; [_syncLastError] no-ops unless the value
    // actually changed, so the frequent index tail costs nothing.
    widget.host.addListener(_syncLastError);
    // Side-chat tab mirror: the registry notifies on register / close /
    // destroy / restore — exactly the moments the container re-renders.
    if (!widget.chromeless) widget.host.addListener(_syncSideTabs);
    // The tabs controller is the switch seam (the strip drives it): an
    // activation must re-run the build that chooses the visible slot.
    if (!widget.chromeless) {
      if (widget.tabsController == null) _ownTabs = ChatTabsController();
      _tabs.addListener(_onTabsControllerChanged);
    }
    _loadPrep();
    _loadEntitlement();
    // Capability gate seed (task 11-13 R4): fire-and-forget negative
    // evidence; the version gate keeps the entry visible while unknown.
    unawaited(widget.host.probeSelectionQuoteSupport());
    _inputController.addListener(() {
      final text = _inputController.text;
      final show =
          (text.startsWith('/') || text.startsWith('\$')) &&
          !text.contains(' ');
      // Rebuild while the popup is open too, not only on the visibility
      // flip: the popup's prefix filter reads the live query, so a stale
      // build here would keep the first frame's unfiltered list (typing
      // `/si` after `/` must narrow to /side).
      if (mounted && (show || _showSlash)) {
        setState(() => _showSlash = show);
      }
      _maybeOpenMentionPicker(text);
      _scheduleDraftPersist();
    });
  }

  /// Re-reads the task row's `lastError` meta into [_lastError] and rebuilds
  /// only when it changed.
  ///
  /// Seeded at initState / after createSession, refreshed on every host
  /// notification (relay overview landing, live index frame). The equality
  /// guard matters: the overview cadence and the live index tail notify the
  /// host continuously, and an unconditional setState would repaint the
  /// transcript for frames that carry no error change at all.
  void _syncLastError() {
    if (!mounted) return;
    final sessionId = _sessionId;
    final next =
        sessionId == null ? null : widget.host.taskLastError(sessionId);
    if (mapEquals(next, _lastError)) return;
    setState(() => _lastError = next);
  }

  /// Reads the stored draft into the composer. Guards against clobbering
  /// anything the user managed to type/pick before the async load landed.
  Future<void> _restoreDraft() async {
    final snapshot = await widget.host.chatDraftStore.restore(_draftKey);
    if (!mounted || snapshot == null) return;
    if (snapshot.text.isNotEmpty && _inputController.text.isEmpty) {
      _inputController.text = snapshot.text;
      _inputController.selection = TextSelection.collapsed(
        offset: snapshot.text.length,
      );
    }
    if (snapshot.files.isNotEmpty && _pendingFiles.isEmpty) {
      setState(() {
        _pendingFiles.addAll([
          for (final f in snapshot.files) _PendingFile(f.name, f.mime, f.bytes),
        ]);
      });
    }
  }

  /// Debounced draft upsert; an emptied composer (the `_send()` success
  /// paths all clear it) converges here into an entry removal.
  void _scheduleDraftPersist() {
    _draftPersistTimer?.cancel();
    _draftPersistTimer = Timer(const Duration(milliseconds: 500), () {
      unawaited(_persistDraft());
    });
  }

  Future<void> _persistDraft() {
    return widget.host.chatDraftStore.saveText(
      _draftKey,
      _inputController.text,
      _pendingFiles.length,
    );
  }

  /// D2: resolve the off-peak queue position bound to this session. The
  /// off-peak list keys each run by its produced `sessionId`; only a
  /// position `>0` renders the card (the official `chatCreated.queued`
  /// fallback is intentionally dropped — design D2/OQ1: no-number and
  /// unbound rows render nothing). A failed pull keeps the card hidden:
  /// it is an enhancement, never an error surface.
  Future<void> _loadOffPeakQueue() async {
    final host = widget.offPeakHost;
    final id = _sessionId;
    if (host == null || id == null) return;
    try {
      final tasks = await host.offPeak.list();
      final match = tasks.where((t) => t.sessionId == id).firstOrNull;
      if (!mounted) return;
      final position = match?.queuePosition;
      final title = match?.title.trim() ?? '';
      setState(() {
        _offPeakQueuePosition =
            (position != null && position > 0) ? position : null;
        _offPeakTaskTitle = title.isEmpty ? null : title;
      });
    } catch (_) {
      // Enhancement only: a failed pull renders no card.
    }
  }

  /// D2 off-peak queue card — the official `$It` component (@315439717),
  /// bound-presentation variant: title = task title (fallback
  /// `chatCreated.defaultTitle`), body = `{queuedAt} · {boundHint}`, moon
  /// icon box, and an optional "open off-peak tasks" action. Hidden until
  /// [_offPeakQueuePosition] is resolved (>0).
  Widget _offPeakQueueCard(BuildContext context) {
    final position = _offPeakQueuePosition;
    if (position == null) return const SizedBox.shrink();
    final title = _offPeakTaskTitle ??
        tr(context, 'offPeak.chatCreated.defaultTitle');
    final body =
        '${trP(context, 'offPeak.chatCreated.queuedAt', ['$position'])}'
        ' · ${tr(context, 'offPeak.chatCreated.boundHint')}';
    return _contentCol(
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          decoration: BoxDecoration(
            color: ZInk.card(context).withValues(alpha: 0.70),
            borderRadius: BorderRadius.circular(ZRadius.tile),
            border: Border.all(
              color: ZInk.cardBorder(context).withValues(alpha: 0.70),
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: ZInk.barTrackSoft(context),
                  borderRadius: BorderRadius.circular(ZRadius.field),
                ),
                child: Icon(ZSymbols.dark_mode,
                    size: 20, color: ZInk.muted(context)),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ZType.bodyStrong.copyWith(
                            color: ZInk.solid(context))),
                    const SizedBox(height: 2),
                    Text(body,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ZType.body.copyWith(
                            color: ZInk.faint(context))),
                  ],
                ),
              ),
              if (widget.onOpenOffPeak != null) ...[
                const SizedBox(width: 12),
                TextButton(
                  onPressed: widget.onOpenOffPeak,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 6),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(ZRadius.field),
                      side: BorderSide(
                          color: ZInk.cardBorder(context)
                              .withValues(alpha: 0.70)),
                    ),
                  ),
                  child: Text(tr(context, 'offPeak.chatCreated.open')),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// @-mention handling: typing `@` at word start opens the mention
  /// picker; the picked reference replaces the trigger and gets a trailing
  /// space. Debounced by the sheet-open flag.
  void _maybeOpenMentionPicker(String text) {
    if (_mentionOpen || !_mentionEnabled) return;
    final sel = _inputController.selection;
    if (!sel.isValid) return;
    final i = sel.baseOffset;
    if (i < 1 || i > text.length) return;
    if (text[i - 1] != '@') return;
    const newlines = '\n';
    final atWordStart =
        i == 1 ||
        text[i - 2] == ' ' ||
        text[i - 2] == newlines;
    if (!atWordStart) return;
    _mentionOpen = true;
    _mentionTriggerEnd = i;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final entry = await showMentionSheet(context, widget.host);
      _mentionOpen = false;
      if (!mounted || entry == null) return;
      final start =
          (_mentionTriggerEnd - 1).clamp(0, _inputController.text.length);
      final next = applyMentionInsert(
          _inputController.text, _mentionTriggerEnd, entry.insert);
      // The `@` trigger is replaced by the full insert + one trailing space.
      _inputController.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(
            offset: start + entry.insert.length + 1),
      );
    });
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final max = _scrollController.position.maxScrollExtent;
    final stick = _scrollController.position.pixels >= max - 40;
    // Scroll notifications arrive per frame: only a flip of the pinned state
    // rebuilds (it toggles the jump-to-bottom button), steady scrolling stays
    // free.
    if (stick == _stickToBottom) return;
    // A FALSE sample taken while OUR OWN programmatic motion carries the
    // viewport (the open/follow glide, jump-to-bottom, keyboard catch-up) is
    // not the reader leaving the bottom: the 200ms glide sweeps the middle
    // of the list and targets an extent ESTIMATE that the descent itself can
    // revise upward, so it can end short of the real maxScrollExtent. Letting
    // that sample stick leaves the pin off for good, and the open auto-load's
    // prepend then anchors to the reading position instead of the newest end
    // (A7 device acceptance, 2026-10-29). The opposite flip — the motion
    // reaching the end — still lands, so the jump-to-bottom glide keeps
    // restoring the pin.
    if (!stick && _viewport.isPositioning) return;
    if (kDebugMode) {
      debugPrint('[anchor] stick=$stick pixels='
          '${_scrollController.position.pixels.toStringAsFixed(1)} max=$max');
    }
    if (mounted) setState(() => _stickToBottom = stick);
  }

  /// Scroll-events router: identity routing, the turn navigator's collapse +
  /// highlight slices, and the history slice forwarded to the viewport
  /// ([TranscriptViewport.onScrollNotification]).
  ///
  /// Identity routing (same pattern as [_onListMetrics]): the subtree has
  /// sibling scrollables — diff cards and expanded code blocks scroll
  /// horizontally — and their notifications bubble through here too. A
  /// horizontal drag would otherwise almost always satisfy the prefetch
  /// window and fire a 60-row history load the user never asked for.
  bool _onListScroll(ScrollNotification n) {
    if (!_scrollController.hasClients) return false;
    final notificationContext = n.context;
    final scrollable = notificationContext == null
        ? null
        : Scrollable.maybeOf(notificationContext);
    if (scrollable == null ||
        !identical(scrollable.position, _scrollController.position)) {
      return false;
    }
    // Expanded-navigator dismissal (design §3.1, four collapse routes):
    // any scroll of THIS list collapses the long-press overlay. No-op
    // while collapsed; identity routing above keeps sibling scrollables
    // (diff cards, code blocks) from dismissing it.
    _turnNavigatorKey.currentState?.collapse();
    // History physics (idle bookkeeping, prefetch/pull triggers, veil lift,
    // ScrollEnd flush) — all inside the viewport.
    _viewport.onScrollNotification(n);
    if (n is ScrollUpdateNotification || n is ScrollEndNotification) {
      // Navigator highlight rides the same pass, post-frame (design §2.2).
      _scheduleActiveQueryUpdate();
    }
    return false;
  }

  /// Keyboard shrink-follow (2026-09-20 真机): with resizeToAvoidBottomInset
  /// the IME animation compresses the list viewport frame by frame while the
  /// scroll offset stays put — content stays anchored to the viewport top and
  /// the newest rows slide under the composer. While pinned to the bottom,
  /// jump along on every shrink frame. jumpTo, not animateTo: the IME
  /// animation already paces the motion (insets arrive per frame), a second
  /// easing curve would fight it. One extra catch-up jump follows the shrink
  /// jump (see [_pinCatchUpPending]) — the SliverList revises its max extent
  /// a frame later. Keyboard-down recovery needs nothing: the offset is
  /// clamped back and the pixels >= max - 40 stick test above keeps holding.
  /// Content growth is not this listener's business — the viewport dimension
  /// doesn't shrink then, and [_scrollToBottom] owns the follow — with one
  /// exception: the pill tail growing at the very end, which no state
  /// notification follows. The
  /// notification's metrics is a detached copy, so routing happens by
  /// position identity: only the main list's scrollable drives the jump (the
  /// floating status strip's own scrollable — a sibling Stack branch — cannot
  /// bubble here; the check keeps the listener honest if it ever moves above
  /// the Stack).
  bool _onListMetrics(ScrollMetricsNotification notification) {
    if (!_scrollController.hasClients) return false;
    final scrollable = Scrollable.maybeOf(notification.context);
    if (scrollable == null ||
        !identical(scrollable.position, _scrollController.position)) {
      return false;
    }
    final previous = _lastViewportDim;
    final dim = notification.metrics.viewportDimension;
    _lastViewportDim = dim;
    final shrunk = previous != null && previous - dim > 0.5;
    final catchUp = _pinCatchUpPending;
    _pinCatchUpPending = shrunk;
    // The pill tail growing is content growth that no state notification
    // follows: the change pill arrives with the repository summary, and the
    // keyboard hands the row back at inset zero. A pinned, idle list lands
    // on the new end itself; under a finger or our own glide the offset stays
    // and the ordinary follow owns the landing.
    final tail = _pillTailExtent();
    final tailGrew = tail > _lastTailExtent + 0.5 &&
        !_scrollController.position.isScrollingNotifier.value;
    _lastTailExtent = tail;
    if (_stickToBottom && (shrunk || catchUp || tailGrew)) {
      debugPrint('[anchor] shrink-follow jump max='
          '${_scrollController.position.maxScrollExtent.toStringAsFixed(1)}');
      _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
    }
    return false;
  }

  Future<void> _loadPrep({bool mayAutoSwitch = true}) async {
    try {
      final prep = await widget.host.prepareWorkspace();
      if (mounted) {
        setState(() => _prep = prep);
        // Model options are the auto switch's target pool (design 10-24 §4);
        // they usually land after the entitlement snapshot. The post-switch
        // re-fetch gates it off (design 11-09 §3): after a manual pick a
        // re-run would rewrite the user's own choice.
        if (mayAutoSwitch) _maybeAutoSwitchStartPlan();
      }
    } catch (_) {}
    if (mounted) setState(() => _skillsLoading = true);
    try {
      final skills = await widget.host.skills();
      if (mounted) setState(() => _skills = skills);
    } catch (_) {
      if (mounted) setState(() => _skills = const []);
    } finally {
      if (mounted) setState(() => _skillsLoading = false);
    }
    try {
      final subagents = await widget.host.mentionSubagents();
      if (mounted) setState(() => _subagents = subagents);
    } catch (_) {
      if (mounted) setState(() => _subagents = const []);
    }
  }

  @override
  void didUpdateWidget(ChatPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.chromeless || oldWidget.isActive == widget.isActive) {
      return;
    }
    if (!widget.isActive) {
      // Tab switch (design 11-13 chip lifecycle): a hidden tab drops the
      // chip; its late terminal must not toast over the visible tab. Pending
      // quote chips die with the hidden composer too.
      _clearSuspendedSend();
      if (_quotes.isNotEmpty) setState(() => _quotes.clear());
      return;
    }
    // A tab just came back on screen: it owns the desk badge again (D10),
    // and a handle revoked while it was hidden gets the resume it had to
    // defer (`_onHostChanged` is gated by `isActive` — M0-b spike E1).
    final sessionId = _sessionId;
    if (sessionId == null) return;
    if (_handle != null) {
      try {
        widget.host.sendViewState(taskId: sessionId);
      } catch (_) {}
    }
    if (_handleRevoked()) unawaited(_resumeOrphan());
  }

  @override
  void dispose() {
    // D10: only the owning page clears the desk badge on its way out. A
    // chromeless tab always lives inside such a host page, which sends the
    // clear itself; and a tab removed from the strip can be disposed in the
    // same async turn that deactivated it, before any rebuild delivers
    // `isActive: false` — gating the clear on that last-built config leaked
    // a bare clear when the ACTIVE tab was closed (D1 regression). Hidden
    // tabs therefore never clear: a hidden tab's teardown must not strip the
    // badge the visible tab just set (M0-b spike F1).
    if (!widget.chromeless) {
      try {
        widget.host.sendViewState();
      } catch (_) {}
    }
    // held this id's reader in both sets — release them so the add-only
    // sets do not outlive the page.
    final sessionId = _sessionId;
    if (sessionId != null) {
      widget.host.forgetDeletedSession(sessionId);
      widget.host.forgetMissingSession(sessionId);
      // Design 3.2 trigger 3: leaving the page aborts uploads still in
      // flight (fire-and-forget — teardown must not wait on the wire).
      // The host's conversation transport may already be gone at teardown
      // (e.g. suspended after opening the web version); teardown must finish.
      if (_pendingFiles.any((f) => f.uploadId != null)) {
        try {
          unawaited(
            widget.host.conversationCommands.attachmentAbortInFlight(sessionId),
          );
        } catch (_) {}
      }
    }
    _handle?.close();
    // Unsubscribe while the State is still alive: RouteObserver.unsubscribe
    // only removes this State from its set, but keeping it above the other
    // teardown lines documents that it must precede super.dispose().
    _routeObserver?.unsubscribe(this);
    widget.host.removeListener(_syncLastError);
    widget.host.removeListener(_onHostChanged);
    widget.host.removeListener(_syncSideTabs);
    if (!widget.chromeless) _tabs.removeListener(_onTabsControllerChanged);
    _ownTabs?.dispose();
    _ownTabs = null;
    _feed.dispose();
    _git.dispose();
    _activityGate.dispose();
    _editingRowId.dispose();
    // Draft flush: a non-empty composer survives page death (back-out,
    // pane switch, hot restart); an already-cleared one was removed by
    // the debounced write after the send that cleared it.
    _draftPersistTimer?.cancel();
    _commandOutcomeSub?.cancel();
    _commandOutcomeSub = null;
    _suspendFallback?.cancel();
    _suspendFallback = null;
    if (_inputController.text.isNotEmpty || _pendingFiles.isNotEmpty) {
      unawaited(_persistDraft());
    }
    _inputController.dispose();
    _viewport.dispose();
    _scrollController.dispose();
    _activeQueryIndex.dispose();
    // The groups (and their elements) died with the page; the registry only
    // held measurement handles, so dropping it is all that is needed.
    _turnGroupKeys.clear();
    _imeOccupied.dispose();
    super.dispose();
  }

  /// Inline edit send (D1): the rewind switch maps onto the 3.14
  /// `workspaceMode` wire field — 'rewind' goes out, preserve stays OFF the
  /// wire (the desktop default; old-desktop compatible, F1). Success closes
  /// the editor; failure toasts and KEEPS the edit state for retry.
  Future<void> _sendUserEdit(
    Map<String, dynamic> target,
    String newText,
    bool rewind,
  ) async {
    // R5/AC6 closure: editUserQuery is restricted in a side chat; the bubble
    // edit plumbing is nulled there, this keeps the command unreachable.
    if (widget.chromeless) return;
    final sessionId = _sessionId;
    if (sessionId == null) return;
    final locale = localeOf(context);
    try {
      await widget.host.conversationCommands.editUserQuery(
        sessionId,
        target,
        newText,
        workspaceMode: rewind ? 'rewind' : null,
      );
      _editingRowId.value = null;
    } catch (e) {
      debugPrint('[chat] editUserQuery: $e');
      if (!mounted) return;
      if (e is CommandSuspendedException) {
        // The editor stays open: the ledger may still deliver the edit.
        _toast(tr(context, 'chat.suspend.pending'));
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            trP(context, 'chat.action.edit.failed', [
              commandErrorCopy('$e', locale) ?? '$e',
            ]),
          ),
        ),
      );
    }
  }

  /// Turn-terminal trigger of the task-overview refresh (design 11-01 §2).
  ///
  /// Observation point = `ConversationState.control.phase` leaving the
  /// running class (`isRunning`: running/prewarming) — the same predicate
  /// the stop button uses. Chosen over scanning `turnHeader.state` for
  /// [turnTerminalPhases] because it is one control field on the live
  /// snapshot, independent of which rows are inside the session's tail
  /// window. `turnHeader.state` may also carry plain `completed` on the
  /// wire (mapped by statusToPhase), so a raw-string compare would miss a
  /// real terminal.
  ///
  /// The refresh is a status-correction net, not the visibility trigger: the
  /// row already entered the overview at create time with `status=null`; the
  /// terminal frame is what turns it into the real status word.
  void _onTurnPhaseChanged() {
    final state = _state;
    if (state == null) return;
    final running = state.isRunning;
    final wasRunning = _turnWasRunning;
    _turnWasRunning = running;
    if (!wasRunning || running) return;
    // User-action trigger: bypass the cadence throttle. The edge is already
    // single-shot (`_turnWasRunning`) and a turn terminal is not a storm
    // source — the anti-swallow wait inside the seam still applies.
    unawaited(widget.host.refreshTaskOverview(bypassThrottle: true));
  }

  Future<void> _subscribe() async {
    final sessionId = _sessionId;
    if (sessionId == null) return;
    try {
      final handle = await widget.host
          .subscribe(sessionId)
          .timeout(const Duration(seconds: 60));
      if (!mounted) {
        await handle.close();
        return;
      }
      await _bindHandle(handle, sessionId: sessionId);
    } catch (e) {
      debugPrint('[chat] subscribe $sessionId failed: $e');
      // A restored side-chat tab whose session no longer exists must leave
      // the container instead of showing a dead tab forever (design §3 /
      // AC9). Only the authoritative refusal counts — a bridge fault keeps
      // the retry banner, exactly like every other page.
      if (widget.chromeless && isSessionNotFoundError(e)) {
        widget.onSideChatUnavailable?.call();
        return;
      }
      if (mounted) setState(() => _error = _subscribeFailureCopy(e));
    }
  }

  /// Adopts [handle] as the page's live subscription: state listeners,
  /// directory seed, auto-switch and the initial scroll. Shared by the first
  /// subscribe and the orphan resume (they must not drift — a resumed handle
  /// needs every listener the original had).
  Future<void> _bindHandle(ChatHandle handle, {required String sessionId}) async {
    final previous = _handle;
    if (previous != null && !identical(previous.state, handle.state)) {
      // Drop the dead subscription's listeners before adopting the fresh
      // state (a resumed handle is a DIFFERENT state object; keeping the old
      // wiring would double-scroll on every later frame). The close is
      // identity-guarded host-side, so it cannot tear down the new one.
      previous.state.removeListener(_scrollToBottom);
      previous.state.removeListener(_onConfigMaybeReverted);
      previous.state.removeListener(_refreshQueryDirectory);
      previous.state.removeListener(_onTurnPhaseChanged);
      previous.state.removeListener(_autoSwitchWhenConfigReady);
      previous.state.removeListener(_onQuotaProviderChanged);
      unawaited(previous.close());
    }
    setState(() {
      _handle = handle;
      _error = null;
      _resumeError = null;
    });
    // mobile-view-state: the desktop shows 「手机正在操作此任务」 from it.
    // D10: a chromeless tab reports the badge only while it is the tab on
    // screen; a background tab binding its handle must not flip the desk
    // badge away from the main conversation.
    if (_ownsViewState) widget.host.sendViewState(taskId: sessionId);
    handle.state.addListener(_scrollToBottom);
    handle.state.addListener(_onConfigMaybeReverted);
    handle.state.addListener(_refreshQueryDirectory);
    // Turn-terminal trigger (design 11-01 §2): seed the observed phase
    // from the first snapshot so a page opened mid-turn still sees the
    // running→terminal edge.
    handle.state.addListener(_onTurnPhaseChanged);
    _turnWasRunning = handle.state.isRunning;
    // Quota banner scope (11-21 R1/R4): an optimistic switch patch or an
    // authoritative config frame must re-judge the banner in the next frame.
    // Narrow by design — the callback compares one provider string per
    // notify (streaming tokens included) and never refetches the snapshot.
    _observedQuotaProvider = _sheetCurrentProviderId;
    handle.state.addListener(_onQuotaProviderChanged);
    // The snapshot may already be applied when the handle resolves —
    // seed the directory now (the memo key makes a redundant call free).
    _refreshQueryDirectory();
    // Start-plan auto switch (design 10-24 §4): the handle's first
    // snapshot may not carry `config` yet — re-check once when it does.
    if (handle.state.config == null) {
      handle.state.addListener(_autoSwitchWhenConfigReady);
    }
    _maybeAutoSwitchStartPlan();
    // Terminal-hysteresis memory rides the parent conversation (subagent
    // rows + backgroundWorks).
    _feed.observe(handle.state);
    // The server snapshot is a tail window (can be as few as 3 rows).
    // The client shows the full history immediately, so
    // auto-load the missing older rows once on open.
    if (handle.state.canLoadOlder) {
      await _viewport.loadOlder();
    }
    // Explicitly position at the newest message: the state listener only
    // fires on LATER updates and misses the initial snapshot.
    _scrollToBottom();
  }

  // ------------------------------------------------- orphan recovery (11-08)

  /// RouteAware registration: [ChatRouteObserverScope] is published by the
  /// composition root (main.dart). Without it (bare test harness) the page
  /// behaves exactly as before — no didPopNext, no resume.
  ///
  /// Embedded (dual-pane) pages never register: they live INSIDE the task
  /// list's route, have no pop of their own, and the list page already owns
  /// the bridge-switching decision there (PRD non-goal: recorded for a
  /// follow-up via a host revoke Listenable).
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // A chromeless tab lives inside the host route: the host page already
    // owns the RouteAware registration, and a second subscriber would
    // compete for `didPopNext` (M0-b spike C1). Same skip as embedded,
    // decided separately because the two flags differ elsewhere.
    final skipRouteAware = widget.embedded || widget.chromeless;
    final observer =
        skipRouteAware ? null : ChatRouteObserverScope.maybeOf(context);
    final route = skipRouteAware ? null : ModalRoute.of(context);
    if (route is PageRoute<dynamic>) {
      if (observer != _routeObserver || route != _route) {
        _routeObserver?.unsubscribe(this);
        _routeObserver = observer;
        _route = route;
        observer?.subscribe(this, route);
      }
    } else if (_routeObserver != null) {
      _routeObserver?.unsubscribe(this);
      _routeObserver = null;
      _route = null;
    }
  }

  /// The visible page's subscription was revoked by a workspace switch while
  /// this page sat in the stack (returning from B to A). Detect it and resume
  /// through the host — the light banner covers the window, sends are
  /// absorbed (no queueing), and a failure lands as classified copy.
  @override
  void didPopNext() {
    if (_handleRevoked()) {
      unawaited(_resumeOrphan());
    }
  }

  /// Host notify: a revoke (workspace switch teardown, terminal-refusal
  /// reroute) only advances a generation — no state change the page listens
  /// to otherwise. Recover only while this page is the VISIBLE route: a hidden
  /// page must not steal the single bridge from the page the user is on
  /// (returning to it fires [didPopNext], which then recovers).
  void _onHostChanged() {
    if (!mounted) return;
    // A recovery through any path (auto retry, another entry's reconnect)
    // ends the failed-takeover episode. Without this the stale flag would
    // resurrect the kicked overlay on a later, unrelated drop.
    if (_takeoverFailed && widget.host.status == DeviceStatus.connected) {
      setState(() => _takeoverFailed = false);
    }
    // A runtime init retry / restart is itself re-pointing the session (the
    // forced re-subscribe advances the revoke generation mid-flight); a
    // notify landing in that window must not start a second, competing
    // resume chain.
    if (_restoring || _recoveringRuntime || _restartingRuntime) {
      return;
    }
    // Draft pages hold no handle; the embedded pane defers to the list page.
    if (widget.embedded || widget.sessionId == null) return;
    // A chromeless tab shares the host route, so `isCurrent` is true even
    // for hidden tabs (M0-b spike E1: a hidden tab stole the single
    // bridge). Only the tab on screen may resume.
    if (widget.chromeless && !widget.isActive) return;
    // A chromeless tab has no route of its own (`_route` is null — the host
    // route's RouteAware seat belongs to the host page), so the isCurrent
    // probe below would veto even the tab on screen; its visibility verdict
    // already came from `isActive` above.
    if (!widget.chromeless && _route?.isCurrent != true) return;
    // A classified failure already on screen means the user's retry is the
    // next move: auto-retrying on every host notify (the directory tail is a
    // frequent notifier) would hammer the open chain.
    if (_resumeError != null) return;
    final sessionId = _sessionId;
    if (sessionId == null || !_handleRevoked()) return;
    // A dead/handed-over link (WebView suspend, kicked, reconnecting) has no
    // bridge to re-point: stay silent until the link is usable again — the
    // reconnect lands as another host notify and this re-runs.
    if (widget.host.status != DeviceStatus.connected ||
        widget.host.kicked) {
      return;
    }
    unawaited(_resumeOrphan());
  }

  /// True when the page holds a handle the host revoked behind its back.
  /// The handle compares its own generation with the host's counter — a
  /// page-initiated close and a fresh subscription both read false.
  bool _handleRevoked() {
    final handle = _handle;
    final sessionId = _sessionId;
    return handle != null && sessionId != null && handle.isRevoked;
  }

  /// Re-points the bridge at this session's workspace and rebinds the page to
  /// the fresh handle. Guarded against concurrent runs (`_restoring`):
  /// the host also merges same-id resumes, this only keeps the UI state
  /// single-owner.
  Future<void> _resumeOrphan() async {
    final sessionId = _sessionId;
    if (sessionId == null || _restoring) return;
    setState(() {
      _restoring = true;
      _resumeError = null;
      _error = null;
    });
    try {
      final handle = await widget.host.resumeSessionOnReturn(sessionId);
      if (!mounted) {
        await handle.close();
        return;
      }
      await _bindHandle(handle, sessionId: sessionId);
    } on SessionResumeException catch (e) {
      debugPrint('[chat] resume $sessionId failed: $e');
      if (!mounted) return;
      setState(() => _resumeError = _resumeFailureCopy(e));
    } catch (e) {
      // Contract violation (the host classifies its own failures) — keep the
      // page out of a silent half-state with the generic retry copy.
      debugPrint('[chat] resume $sessionId failed unexpectedly: $e');
      if (!mounted) return;
      setState(() => _resumeError = tr(context, 'chat.resume.failed.subscribe'));
    } finally {
      if (mounted) setState(() => _restoring = false);
    }
  }

  /// The retry behind the classified failure banner. Connection-level
  /// failures reuse the documented manual recovery (AC5): a kicked or
  /// non-connecting link goes through [SessionLinkPort.reconnect] first — the
  /// only way out of `kicked` — and a connecting link is merely waited on
  /// again (same split as TaskOpenPage's retry).
  void _retryResume() {
    final link = widget.host;
    if (link.kicked ||
        (link.status != DeviceStatus.connected &&
            link.status != DeviceStatus.connecting)) {
      unawaited(link.reconnect());
    }
    unawaited(_resumeOrphan());
  }

  /// Classified copy for a resume failure (never the desktop's raw line).
  String _resumeFailureCopy(SessionResumeException e) {
    final key = switch (e.failure) {
      SessionResumeFailure.scopeUnknown => 'chat.resume.failed.scopeUnknown',
      SessionResumeFailure.foreignWorkspace => 'chat.resume.failed.foreignWorkspace',
      SessionResumeFailure.openAborted => 'chat.resume.failed.aborted',
      SessionResumeFailure.subscribe => 'chat.resume.failed.subscribe',
      SessionResumeFailure.sessionMissing => 'chat.resume.failed.sessionMissing',
    };
    return tr(context, key);
  }

  /// The subscribe banner's copy for a failure (R6, 11-07). Same chain as
  /// the page's queue-failure toast (B-06), with the runtime classification
  /// in front — a cold per-workspace runtime is the ONE actionable dead end
  /// here (only a desktop-side open of that workspace resolves it), and the
  /// desktop's raw English line must not be what the user reads. A
  /// not-ready link (`StateError('not connected')` / timeouts) maps to the
  /// connection copy through [commandErrorCopy]; business codes through
  /// [businessErrorCopy]; anything unknown keeps its raw text (unclassified
  /// failures must not be re-labeled).
  String _subscribeFailureCopy(Object error) {
    // The scoped reroute (11-08) classifies its own failures: they must land
    // as the categorized copy, not as a raw exception string.
    if (error is SessionResumeException) return _resumeFailureCopy(error);
    final locale = localeOf(context);
    if (isAgentRuntimeNotRunningError(error)) {
      return trLocale(locale, 'tasks.agentRuntimeNotRunning');
    }
    return commandErrorCopy('$error', locale) ??
        businessErrorCopy('$error', locale) ??
        '$error';
  }

  // ----------------------------------- runtime init & restart (11-24 R2/R4)

  /// Retry of a failed runtime initialization (design 11-24 §2.3, R-02):
  /// the desktop only re-runs the publisher when the `retryInitialization`
  /// it receives EQUALS the failed state's `attemptId` — a fresh value
  /// would silently reuse the old publisher. So the current attempt id is
  /// read and passed back VERBATIM, and the forced re-subscribe's fresh
  /// handle takes over the page ([_bindHandle]); the old one is revoked
  /// host-side and would be orphaned otherwise.
  Future<void> _retryRuntimeInit() async {
    final sessionId = _sessionId;
    final state = _state;
    if (sessionId == null || state == null || _recoveringRuntime) return;
    final attemptId = state.runtimeInitAttemptId;
    if (attemptId == null || attemptId.isEmpty) return;
    setState(() => _recoveringRuntime = true);
    try {
      final handle = await widget.host
          .forceResubscribe(sessionId, retryInitialization: attemptId)
          .timeout(const Duration(seconds: 60));
      if (!mounted) {
        await handle.close();
        return;
      }
      await _bindHandle(handle, sessionId: sessionId);
    } catch (e) {
      debugPrint('[chat] runtime init retry $sessionId failed: $e');
      if (!mounted) return;
      final locale = localeOf(context);
      _toast(
        trP(context, 'chat.op.failed', [
          commandErrorCopy('$e', locale) ?? '$e',
        ]),
      );
    } finally {
      if (mounted) setState(() => _recoveringRuntime = false);
    }
  }

  /// 「重启任务」 (design 11-24 §4): restarts the session's desktop runtime,
  /// then forces a fresh subscription. The host's invalidateWorkspaceRuntime
  /// only FORGETS the acked subscription server-side (no fault is pushed to
  /// the client), so without the re-subscribe the page would keep rendering
  /// a dead subscription. Both the typed unsupported refusal and generic
  /// failures get their own copy.
  Future<void> _restartRuntime() async {
    final sessionId = _sessionId;
    if (sessionId == null || _restartingRuntime) return;
    setState(() => _restartingRuntime = true);
    try {
      await widget.host.restartSessionRuntime(sessionId);
      // R-04: the desktop invalidated the runtime behind this subscription;
      // release the old handle and adopt the fresh one.
      final handle = await widget.host
          .forceResubscribe(sessionId)
          .timeout(const Duration(seconds: 60));
      if (!mounted) {
        await handle.close();
        return;
      }
      await _bindHandle(handle, sessionId: sessionId);
    } on SessionRestartUnsupportedException catch (e) {
      debugPrint('[chat] restart $sessionId unsupported: $e');
      if (!mounted) return;
      _toast(tr(context, 'chat.more.restartUnsupported'));
    } catch (e) {
      debugPrint('[chat] restart $sessionId failed: $e');
      if (!mounted) return;
      _toast(tr(context, 'chat.more.restartFailed'));
    } finally {
      if (mounted) setState(() => _restartingRuntime = false);
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      final max = _scrollController.position.maxScrollExtent;
      // Follow only when content actually grew (new rows appended);
      // in-place refreshes (background-task progress) never move the view.
      final grew = _lastContentBottom == null || max > _lastContentBottom! + 0.5;
      _lastContentBottom = max;
      // A prepend's compensation chain owns the viewport while pending —
      // its stick landing re-lands on the MEASURED newest end. An
      // animateTo(max) fired in between races it on the SliverList's
      // extent ESTIMATE (tall rows skew it by hundreds of px) and the
      // loser's target survives: the offset parks past the true end
      // (09-22 round 13 test: expected the true bottom, landed 160px
      // past it after the extent estimate shrank).
      if (!grew || !_stickToBottom || _viewport.compensationInFlight) {
        if (kDebugMode) {
          debugPrint('[anchor] follow-skip grew=$grew stick=$_stickToBottom '
              'px=${_scrollController.position.pixels.toStringAsFixed(1)}');
        }
        return;
      }
      if (kDebugMode) {
        debugPrint('[anchor] follow-fire px='
            '${_scrollController.position.pixels.toStringAsFixed(1)}');
      }
      _animateToBottom();
    });
  }

  /// Scrolls to the newest row (200ms easeOut) — the one motion shared by the
  /// follow-on-new-content pass above and the jump-to-bottom button's tap.
  void _animateToBottom() {
    if (!_scrollController.hasClients) return;
    if (kDebugMode) {
      debugPrint('[anchor] anim-bottom px='
          '${_scrollController.position.pixels.toStringAsFixed(1)} '
          'stick=$_stickToBottom from='
          '${StackTrace.current.toString().split('\n').take(5).join(' / ')}');
    }
    _scrollController.animateTo(
      _scrollController.position.maxScrollExtent,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOut,
    );
  }

  // ---------------------------------------------------- turn navigator

  /// Directory refresh (design §2.1 / D5): every state notification
  /// recomputes the projection. A `(length, first, last)` shape key missed
  /// in-place middle-row upserts — a `kind` change moves a row into or out
  /// of the directory without touching the window edges — and left a stale
  /// directory behind. The recompute costs the same order as the grouping
  /// pass that misses its memo on the same notification; the value-equality
  /// gate keeps an unchanged directory from [setState]-ing or replacing the
  /// list instance.
  void _refreshQueryDirectory() {
    final state = _state;
    if (state == null || !mounted) return;
    final next = turnNavigatorQueryRowIds(state.rows);
    if (listEquals(next, _queryRowIds)) return;
    setState(() => _queryRowIds = next);
    // The highlight may follow the new directory (a fresh query appended
    // while pinned to the bottom arrives without any scroll notification).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _updateActiveQueryIndex();
    });
  }

  /// Highlight scheduling: scroll notifications fire BEFORE their frame's
  /// layout, so computing inline reads the PREVIOUS frame's boxes — a jump
  /// or drag release would leave the highlight one layout behind with
  /// nothing to correct it. Scheduling post-frame reads the settled layout
  /// instead (coalesced to one pass per frame).
  bool _activeQueryScheduled = false;

  void _scheduleActiveQueryUpdate() {
    if (_activeQueryScheduled || _queryRowIds.length < 2) return;
    _activeQueryScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _activeQueryScheduled = false;
      if (mounted) _updateActiveQueryIndex();
    });
  }

  /// Highlight pass (design §2.2 / D6): the uppermost VISIBLE query group
  /// wins — among groups whose top lies in the viewport window
  /// `[viewportTop - 40, viewportBottom)`, the smallest top. When no query
  /// top is visible, the nearest group above the line wins (the largest top
  /// below `viewportTop - 40`). A group laid out only in the cacheExtent
  /// below the viewport (`top >= viewportBottom`) is not visible yet and
  /// never pre-highlights the next query. When no query group is measurable
  /// (viewport deep inside a long answer, beyond the layout cache), the
  /// current value stands — no flicker.
  ///
  /// Measurement goes through the page's per-group [GlobalKey] registry
  /// (task 11-19 step 4): every built group's box is read directly instead
  /// of walking the list's element tree with `visitChildElements` on every
  /// scroll frame. Entries whose element is unmounted (`currentContext ==
  /// null`) are skipped — that is the "not built / scrolled away" case, the
  /// same one the traversal saw as an absent child.
  void _updateActiveQueryIndex() {
    final queries = _queryRowIds;
    if (queries.length < 2 || !_scrollController.hasClients) return;
    final viewport = _listViewportBox();
    if (viewport == null) return;
    final viewportTop = viewport.localToGlobal(Offset.zero).dy;
    final viewportBottom = viewportTop + viewport.size.height;
    double? belowTop;
    int? belowIndex;
    double? aboveTop;
    int? aboveIndex;
    for (var index = 0; index < queries.length; index++) {
      final key = _turnGroupKeys[queries[index]];
      final box = key?.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) continue;
      final top = box.localToGlobal(Offset.zero).dy;
      if (top >= viewportTop - 40 && top < viewportBottom) {
        if (belowTop == null || top < belowTop) {
          belowTop = top;
          belowIndex = index;
        }
      } else if (top < viewportTop - 40) {
        if (aboveTop == null || top > aboveTop) {
          aboveTop = top;
          aboveIndex = index;
        }
      }
      // top >= viewportBottom: built only in the layout cache, not visible —
      // no branch takes it (the old at/over-line test let it win the
      // highlight rows ahead of the reader's position).
    }
    final active = belowIndex ?? aboveIndex;
    if (active == null || active == _activeQueryIndex.value) return;
    _activeQueryIndex.value = active;
  }

  /// Navigator tap (design §2.3): detach the bottom pin, then land the
  /// tapped query on the viewport top — measured, never estimated
  /// (chat-conventions §9). The gates keep the jump from racing an active
  /// drag, a prepend compensation chain, or another programmatic scroll.
  void _jumpToQuery(int rowId) {
    // Tap closures hold the directory instance of their build, which the
    // page may have refreshed since. A stale cell must not detach the
    // bottom pin for a jump that cannot happen (design D1) — bail before
    // any side effect.
    final queryIndex = _queryRowIds.indexOf(rowId);
    if (queryIndex == -1) {
      debugPrint('[nav] stale-cell rowId=$rowId');
      return;
    }
    if (!_scrollController.hasClients) return;
    if (!_viewport.canJumpToQuery) return;
    _jumpQueryIndex = queryIndex;
    _jumpOriginPixels = _scrollController.position.pixels;
    _jumpOriginStick = _stickToBottom;
    if (_stickToBottom && mounted) setState(() => _stickToBottom = false);
    _landOnQuery(rowId, hop: 0);
  }

  /// Measured landing on a query turn group: `target = pixels +
  /// (boxTop - viewportTop)` from real RenderBoxes; off-window targets
  /// get the cache widened (hop 0) or a proportional probe (hop 1) first so
  /// layout walks in — the estimate only positions the probe or sizes the
  /// cache, never the final landing.
  Future<void> _landOnQuery(int rowId, {required int hop}) async {
    if (!mounted) {
      _jumpCacheExtent = null;
      return;
    }
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    final viewport = _listViewportBox();
    if (viewport == null) {
      _jumpCacheExtent = null;
      return;
    }
    final viewportTop = viewport.localToGlobal(Offset.zero).dy;
    final groupKey = ValueKey('turn-$rowId');
    RenderBox? box;
    for (final (widget, candidate) in _builtGroups()) {
      if (widget.key == groupKey) {
        box = candidate;
        break;
      }
    }
    if (box != null) {
      final target = (position.pixels +
              (box.localToGlobal(Offset.zero).dy - viewportTop))
          .clamp(0.0, position.maxScrollExtent);
      debugPrint('[nav] jump rowId=$rowId hop=$hop '
          'px=${position.pixels.toStringAsFixed(1)} -> '
          '${target.toStringAsFixed(1)}');
      // Keep the widened cache through the glide: restoring it first lets
      // the SliverList revert to the extent ESTIMATE mid-flight and the
      // animation gets clamped by the noisy value (parks short of the true
      // end). With the cache wide, max stays exact for the whole flight.
      await _scrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
      _settleJump();
      return;
    }
    if (hop == 0) {
      // Off-window target: widen the layout cache for a frame so
      // SliverList lays out down/up to it, then measure (the width covers
      // both directions at the current extent, ×2 headroom for the
      // SliverList's extent estimate — same ceiling as the anchor chain).
      final widened = math.min(
        (position.maxScrollExtent + position.viewportDimension) * 2,
        debugJumpMaxCacheExtent,
      );
      debugPrint('[nav] widen rowId=$rowId hop=0 '
          'px=${position.pixels.toStringAsFixed(1)} '
          'cache=${widened.toStringAsFixed(1)}');
      setState(() {
        _jumpCacheExtent = widened;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _landOnQuery(rowId, hop: 1);
      });
      return;
    }
    if (hop == 1) {
      // Still not built with the widened cache (enormous session):
      // proportional probe — the probe offset is the same-scale estimate as
      // the widened maxScrollExtent itself, so its error stays far below
      // the widened radius. The next frame's measured landing is the only
      // landing (chat-conventions §9). The max here is the WIDENED-window
      // estimate: the cache is not restored until [_settleJump].
      final fraction = queryJumpFraction(_jumpQueryIndex, _queryRowIds.length);
      final probe = (position.maxScrollExtent * fraction)
          .clamp(0.0, position.maxScrollExtent)
          .toDouble();
      debugPrint('[nav] probe rowId=$rowId hop=1 '
          'fraction=${fraction.toStringAsFixed(3)} '
          'px=${position.pixels.toStringAsFixed(1)} -> '
          '${probe.toStringAsFixed(1)}');
      _scrollController.jumpTo(probe);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _landOnQuery(rowId, hop: 2);
      });
      return;
    }
    // Degenerate: unmeasurable even at the proportional probe. Give up back
    // at the pre-jump offset — never at the probe estimate — then restore
    // the cache and clamp against the restored layout.
    final origin = _jumpOriginPixels
        .clamp(0.0, position.maxScrollExtent)
        .toDouble();
    debugPrint('[nav] give-up rowId=$rowId '
        'back=${_jumpOriginPixels.toStringAsFixed(1)}');
    _scrollController.jumpTo(origin);
    // The scroll sample that jump delivers may still read a max-extent
    // ESTIMATE far past the real end, so the pin is not left to it.
    if (_jumpOriginStick && mounted) setState(() => _stickToBottom = true);
    _settleJump();
  }

  /// Restores the jump's widened cacheExtent, then clamps the settled
  /// offset against the REAL maxScrollExtent of the restored layout
  /// (design D2): the glide/probe ran on the widened estimate, so it can
  /// park past the content the restored list actually lays out — that
  /// surplus is unpainted blank viewport. No-op when no widen is
  /// outstanding.
  void _settleJump() {
    if (_jumpCacheExtent == null) return;
    if (!mounted) return;
    setState(() => _jumpCacheExtent = null);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final position = _scrollController.position;
      final before = position.pixels;
      if (!shouldClampAfterRestore(before, position.maxScrollExtent)) return;
      debugPrint('[nav] clamp-after-restore px=${before.toStringAsFixed(1)} '
          '-> max=${position.maxScrollExtent.toStringAsFixed(1)}');
      _scrollController.jumpTo(position.maxScrollExtent);
    });
  }

  void _toast(String message) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  /// Starts the ledger's termination feed (idempotent). The UI only learns
  /// about a suspension from a typed send result, so subscribing at the
  /// send entry — before the RPC — closes the "terminal lands before the
  /// chip exists" race.
  void _ensureCommandOutcomeSubscription() {
    if (_commandOutcomeSub != null) return;
    try {
      _commandOutcomeSub = widget.host.conversationCommands.commandOutcomes
          .listen(
        _onCommandOutcome,
        onError: (Object error) {
          debugPrint('[chat] command outcome stream: $error');
        },
      );
    } catch (error) {
      // Partial test transports (noSuchMethod fakes) may not implement the
      // accessor; production always does.
      debugPrint('[chat] command outcome stream unavailable: $error');
    }
  }

  /// The suspension chip's only upgrade source. The ledger binds a whole
  /// resend chain to its root commandId, so the chip follows that root
  /// across the resend's fresh commandId (design: 重发成功状态衔接).
  void _onCommandOutcome(CommandLedgerOutcome outcome) {
    final root = _suspendedSendId;
    if (root == null || outcome.rootCommandId != root) return;
    if (!mounted) return;
    // A hidden side-chat tab dropped its chip on the tab switch; a late
    // terminal must not toast over the visible tab.
    if (widget.chromeless && !widget.isActive) return;
    final sessionId = _suspendedSessionId;
    if (sessionId != null &&
        outcome.sessionId != null &&
        outcome.sessionId != sessionId) {
      return;
    }
    switch (outcome.settlement) {
      case CommandLedgerSettlement.delivered:
        // Normal sent flow: the message has landed, so the composer text
        // and its attachments are consumed.
        _clearSuspendedSend(clearInput: true, clearFiles: true);
      case CommandLedgerSettlement.rejected:
      case CommandLedgerSettlement.failed:
        final reason =
            outcome.decision?.reasonCode ??
            outcome.decision?.wireStatus ??
            outcome.settlement.name;
        _clearSuspendedSend();
        _toast(trP(context, 'chat.send.failed', [reason]));
      case CommandLedgerSettlement.timedOut:
        _clearSuspendedSend();
        _toast(
          trP(context, 'chat.send.failed', [
            tr(context, 'chat.error.timeout'),
          ]),
        );
      case CommandLedgerSettlement.superseded:
      case CommandLedgerSettlement.abandoned:
        // Internal transitions only: keep the chip bound to the root — the
        // resend's own terminal carries the same rootCommandId.
        break;
    }
  }

  /// Arms the chip for [commandId]. The fallback timer mirrors the ledger's
  /// bounded lifetime (TTL 2min) so a gate-close handoff — which settles the
  /// item silently — cannot leave the composer locked forever.
  void _armSuspendedSend(String commandId, String sessionId) {
    setState(() {
      _suspendedSendId = commandId;
      _suspendedSessionId = sessionId;
    });
    _ensureCommandOutcomeSubscription();
    _suspendFallback?.cancel();
    _suspendFallback = Timer(_suspendFallbackDelay, () {
      _suspendFallback = null;
      if (!mounted || _suspendedSendId == null) return;
      _clearSuspendedSend();
      _toast(
        trP(context, 'chat.send.failed', [
          tr(context, 'chat.error.timeout'),
        ]),
      );
    });
  }

  void _clearSuspendedSend({
    bool clearInput = false,
    bool clearFiles = false,
  }) {
    _suspendFallback?.cancel();
    _suspendFallback = null;
    if (clearInput) _inputController.clear();
    if (!mounted) return;
    setState(() {
      _suspendedSendId = null;
      _suspendedSessionId = null;
      if (clearFiles) _pendingFiles.clear();
    });
  }

  /// Config-revert notice (design 09-25 D3): an authoritative snapshot
  /// overrode a still-fresh optimistic model/thought switch (the command
  /// was lost in a bridge swing) — surface it instead of silently
  /// snapping the sheet back. The state flag is consume-on-read; the
  /// `state.updated` confirmation path never sets it.
  ///
  /// Design 10-01: before reverting honestly, a switch that is still fresh
  /// (≤15s) and never retried is re-sent ONCE with the same parameters —
  /// the desktop's enqueue path cannot replay model switches, so the app
  /// bridges the crash window itself. A second override always falls back
  /// to the revert notice; no loops.
  void _onConfigMaybeReverted() {
    final state = _handle?.state;
    if (state == null || !state.consumeConfigReverted()) return;
    final last = _lastSwitch;
    final retryable = last != null &&
        !last.retried &&
        clock.now().difference(last.at) <= _switchRetryWindow;
    if (retryable) {
      last.retried = true;
      unawaited(_retryLastSwitch(last));
      return;
    }
    if (!mounted) return;
    _toast(tr(context, 'chat.sheet.switchReverted'));
  }

  /// How long after a switch its bridge-lost re-send is still worth trying.
  static const Duration _switchRetryWindow = Duration(seconds: 15);

  /// Re-issues the lost switch (same parameters — the command is a setting,
  /// idempotent) and re-lands the optimistic patch; any failure or a later
  /// override lands on the honest revert notice (see above).
  Future<void> _retryLastSwitch(_LastSwitch last) async {
    debugPrint('[chat] switch retry '
        'model=${last.model} thought=${last.thought}');
    try {
      await widget.host.conversationCommands.switchModelConfig(
        last.sid,
        provider: last.provider,
        model: last.model,
        thought: last.thought,
      );
    } catch (e) {
      debugPrint('[chat] switch retry failed: $e');
      if (!mounted) return;
      _toast(tr(context, 'chat.sheet.switchReverted'));
      return;
    }
    last.patch();
    if (!mounted) return;
    _toast(tr(context, 'chat.sheet.switchRetrying'));
  }

  /// Switches the live session to [option] — the config sheet's model-tap
  /// branch, extracted so the Start-plan auto switch rides the exact same
  /// chain (design 10-24 §4): thought-validity fallback, optimistic patch,
  /// lost-ack revert trace and the one-shot retry record.
  ///
  /// [closeSheet] is the sheet's own choreography (pop + pending toast). The
  /// auto switch runs on the page's context outside any sheet, so it keeps
  /// the sheet open and reports with its own toast; nothing else differs.
  /// Returns whether the command was accepted or optimistically applied
  /// (a transport failure on the lost-ack path counts as pending), false on
  /// an explicit rejection.
  Future<bool> switchModel(
    ConfigOptionValue option, {
    bool closeSheet = true,
  }) async {
    final sid = _sessionId;
    final state = _state;
    if (sid == null || sid.isEmpty || state == null) return false;
    final (provider, model) = _splitModelValue(option.value);
    // thought must be valid for the target model: keep current if
    // supported, else fall back to a level the target actually has
    // (design 11-09 §3) — the target option carries the per-model table.
    // Models without a table (null/empty) keep the pre-11-09 chain verbatim.
    final currentThought = state.currentThought;
    final thoughtOption = _prep?.option('thought_level');
    final targetLevels = option.modelThoughtLevels;
    final String thought;
    if (targetLevels != null && targetLevels.isNotEmpty) {
      final targetDefault = option.modelDefaultThoughtLevel;
      thought =
          currentThought.isNotEmpty && targetLevels.contains(currentThought)
          ? currentThought
          : targetDefault != null && targetLevels.contains(targetDefault)
          ? targetDefault
          // Desktop default semantics: the last level (values.at(-1)).
          : targetLevels.last;
    } else {
      thought =
          currentThought.isNotEmpty &&
              (thoughtOption?.options.any((o) => o.value == currentThought) ??
                  false)
          ? currentThought
          : '${thoughtOption?.currentValue ?? (currentThought.isNotEmpty ? currentThought : 'enabled')}';
    }
    // Config exactly as the switch leaves it — the optimistic patch lands
    // it, the lost-ack path arms the revert trace with the same value.
    Map<String, dynamic> switchedConfig() => {
      ...?state.config,
      'provider': provider,
      'model': model,
      'thought': thought,
    };
    void patch() => state.optimisticPatch({'config': switchedConfig()});
    _lastSwitch = _LastSwitch(sid, provider, model, thought, patch);
    return _apply(
      context,
      () => widget.host.conversationCommands.switchModelConfig(
        sid,
        provider: provider,
        model: model,
        thought: thought,
      ),
      // Accepted (design 10-02 Step 3): clear any trace armed earlier —
      // old-config snapshots from here on are the desktop's pending
      // semantics, never a lost command.
      onAccepted: () {
        state.clearConfigRevertTrace();
        patch();
        // B re-fetch (design 11-09 §3): the prep snapshot that fed the
        // thought picker predates this switch. Fire-and-forget; auto switch
        // stays gated off — this is a manual pick. A lost ack does not
        // re-fetch: the command may be swallowed, so the old prep is no
        // worse than a possibly-unchanged new one, and the revert trace must
        // stay the only signal.
        unawaited(_loadPrep(mayAutoSwitch: false));
      },
      // PRD 09-19: a lost ack (bridge reconnect window) is not a rejection
      // — land the patch anyway and ARM the revert trace: an authoritative
      // snapshot still carrying the old config is now evidence of a
      // swallowed command (design 10-02 Step 3).
      onTimeoutOptimistic: () {
        patch();
        state.armConfigRevertTrace({'config': switchedConfig()});
      },
      closeSheet: closeSheet,
    );
  }

  Future<void> _run(String errorPrefix, Future<dynamic> Function() run) async {
    // Read the locale before the async gap: [businessErrorCopy] needs it, and
    // it must not receive a BuildContext.
    final locale = UiSettingsProvider.of(context)?.locale ?? 'zh-CN';
    try {
      final res = await run();
      // This verdict is mirrored verbatim (De Morgan) by [_ackOk] — the
      // delete flow's pop gate. Change one, change the other.
      if (res is Map &&
          res['status'] != null &&
          res['status'] != 'accepted' &&
          res['status'] != 'noop') {
        final reason = '${res['reasonCode'] ?? res['status']}';
        // Known reasonCodes get plain-language copy (the side-chat guard);
        // everything else keeps the raw code (unchanged).
        _toast('$errorPrefix: ${commandErrorCopy(reason, locale) ?? reason}');
      }
    } catch (e) {
      // Raw error to the log; the snack bar gets plain language for the
      // known transport shapes (commandErrorCopy, R3).
      debugPrint('[chat] $errorPrefix: $e');
      if (e is CommandSuspendedException) {
        // Operation commands (compact, goal pause/resume, retryTurn,
        // applyFileRewind, deleteSession fallback…): the ledger owns the
        // retry and the terminal outcome; the entry only announces the
        // suspension (design 11-13 UI 形态).
        if (mounted) _toast(tr(context, 'chat.suspend.pending'));
        return;
      }
      _toast(
        commandErrorCopy('$e', locale) ??
            businessErrorCopy('$e', locale) ??
            '$errorPrefix: $e',
      );
    }
  }

  // ------------------------------------------------------------ sending

  String _guessMime(String fileName) {
    final ext = fileName.split('.').last.toLowerCase();
    return switch (ext) {
      'png' => 'image/png',
      'jpg' || 'jpeg' => 'image/jpeg',
      'gif' => 'image/gif',
      'webp' => 'image/webp',
      'svg' => 'image/svg+xml',
      'pdf' => 'application/pdf',
      'txt' || 'md' || 'log' => 'text/plain',
      'json' => 'application/json',
      'zip' => 'application/zip',
      _ => 'application/octet-stream',
    };
  }

  /// Attachment size precheck cap (D6, F5): 20 MB — the desktop's upload
  /// limit (`attachmentMaxBytes`, runtime @316324877). The official
  /// composer enforces the same bound client-side before the wire.
  static const _kMaxAttachmentBytes = 20 * 1024 * 1024;

  Future<void> _pickFiles() async {
    try {
      final result = await FilePicker.pickFiles(
        withData: true,
        allowMultiple: true,
      );
      if (result == null) return;
      var rejected = 0;
      final before = _pendingFiles.length;
      setState(() {
        for (final file in result.files) {
          final bytes = file.bytes;
          if (bytes == null) continue;
          // Oversize precheck: reject before the entry even lands in the
          // pending bar (official `chat.attachments.maxFileSize` behavior).
          if (bytes.lengthInBytes > _kMaxAttachmentBytes) {
            rejected++;
            continue;
          }
          _pendingFiles.add(
            _PendingFile(file.name, _guessMime(file.name), bytes),
          );
        }
      });
      // Persist the newly-landed attachments immediately (design 10-20):
      // byte writes are one-shot per pick, no debounce.
      final store = widget.host.chatDraftStore;
      for (var i = before; i < _pendingFiles.length; i++) {
        final f = _pendingFiles[i];
        unawaited(
          store.putAttachment(
            _draftKey,
            i,
            name: f.fileName,
            mime: f.mime,
            bytes: f.bytes,
          ),
        );
      }
      if (rejected > 0 && mounted) {
        _toast(trP(context, 'chat.attach.tooLarge', ['20']));
      }
    } catch (e) {
      if (mounted) _toast(trP(context, 'chat.attach.pickFailed', ['$e']));
    }
  }

  /// Uploads the pending files in order. Returns null when the user removed
  /// a file mid-upload (design 3.2): the removal-triggered abort ends the
  /// send flow, and _send tells the user the message was not sent.
  Future<List<Map<String, dynamic>>?> _uploadPending(String sessionId) async {
    final uploaded = <Map<String, dynamic>>[];
    // Snapshot the list: a mid-upload removal reindexes _pendingFiles, so
    // the file objects (not indexes) identify the in-flight upload.
    final files = List<_PendingFile>.of(_pendingFiles);
    // Taken before any await: the onBegin callback may run after the page
    // is disposed, when `widget` must not be read.
    final transport = widget.host.conversationCommands;
    for (var i = 0; i < files.length; i++) {
      final file = files[i];
      if (!_pendingFiles.contains(file)) return null;
      final Map<String, dynamic> descriptor;
      try {
        descriptor = await transport.attachmentPut(
          sessionId,
          fileName: file.fileName,
          mime: file.mime,
          bytes: file.bytes,
          onBegin: (uploadId) {
            file.uploadId = uploadId;
            // The upload id exists only after the begin answer: a removal or
            // page teardown during that round trip could not abort the upload
            // yet, so abort it here instead of uploading a file nobody
            // references.
            if (mounted && _pendingFiles.contains(file)) return;
            unawaited(transport.attachmentAbort(sessionId, uploadId));
          },
          onProgress: (p) {
            if (!mounted) return;
            setState(() => _uploadProgress = (i + p) / files.length);
          },
        );
      } catch (_) {
        // A removed file aborted this upload; that failure is the removal,
        // not an error to surface. Real failures reach _send's catch.
        file.uploadId = null;
        if (!_pendingFiles.contains(file)) return null;
        rethrow;
      }
      file.uploadId = null;
      if (!_pendingFiles.contains(file)) return null;
      uploaded.add(descriptor);
    }
    return uploaded;
  }

  Future<void> _send() async {
    final text = _inputController.text.trim();
    if (_sending) return;
    if (text.isEmpty && _pendingFiles.isEmpty) {
      // Quote-only tap (task 11-13 R1): armed quotes keep the send button
      // live, but ZGo never sends an empty-body text (product choice — the
      // schema itself tolerates text:'', 11-14 second check) — say what is
      // missing instead of silently swallowing the tap.
      if (_quotes.isNotEmpty) {
        _toast(tr(context, 'chat.input.hint.quoted'));
      }
      return;
    }
    // The ledger owns a suspended send's retry (task 11-13): until its
    // terminal lands, the whole composer input is locked — an edited text
    // or a second tap must never produce a duplicate message.
    if (_suspendedSendId != null) return;
    // Absence guards (10-06 tombstone + 10-11 sessionNotFound terminal):
    // a deleted-elsewhere or refused session accepts no sends — the
    // slash-bar shortcuts below route here directly, past the greyed
    // button.
    if (_tombstoned || _sessionMissing) return;
    // Orphan-resume window (11-08, AC2): the bridge is being re-pointed at
    // this session's workspace; any RPC now would travel the WRONG scope and
    // come back as `session not found`. Absorb the tap (zero RPC, no queue —
    // the user re-taps once the banner clears).
    if (_restoring) return;
    // Selection quote limits (task 11-13 R3): refuse before any RPC or
    // session creation so an over-limit set cannot half-send.
    final quoteError = conversationQuoteLimitErrorKey(_quotes);
    if (quoteError != null) {
      _toast(tr(context, quoteError));
      return;
    }
    // Subscribe before any RPC: a suspension's terminal settlement can
    // arrive before the typed result is handled on a fast bridge.
    _ensureCommandOutcomeSubscription();
    HapticFeedback.lightImpact();

    // Builtin side-chat aliases (R1/R2, design §5/D7): `/side [text]` and
    // `/btw [text]` are consumed here — the slash text never reaches any
    // conversation. A side-chat composer passes straight through: R5's
    // nesting protection is two legs, and this is the second (step C1 hides
    // the popup entry; the backend sets no guard on the create command).
    switch (sideChatVerdict(
      text: text,
      sideChat: widget.chromeless,
      draft: _sessionId == null,
      hasAttachments: _pendingFiles.isNotEmpty,
      creating: _creatingSideChat,
    )) {
      case SideChatVerdict.passThrough:
        break;
      case SideChatVerdict.creating:
        // A double submit while the create RPC is in flight: swallow it.
        return;
      case SideChatVerdict.draft:
        // Drafts have no parent session; the popup is hidden there too, so
        // this is the manual-typing dead end (R5/design §5).
        _toast(tr(context, 'sideChat.draftGuard'));
        return;
      case SideChatVerdict.attachments:
        // The create command has no attachment payload — refusing beats
        // silently dropping the files (the plain send would ship them with
        // the literal slash text).
        _toast(tr(context, 'sideChat.attachmentsUnsupported'));
        return;
      case SideChatVerdict.create:
        // Fire-and-forget: creation + insert + switch is its own async flow
        // (step C3). Consuming the submit here (instead of awaiting) keeps
        // `_send`'s existing slash chain untouched; the flag debounces a
        // second submit until that flow settles.
        final firstInput = SideChatCommand.parse(text)?.firstInput;
        setState(() {
          _showSlash = false;
          _creatingSideChat = true;
        });
        unawaited(
          _createSideChat(firstInput: firstInput).whenComplete(() {
            if (mounted) setState(() => _creatingSideChat = false);
          }),
        );
        return;
    }

    // Slash commands (as in the web composer).
    if (text == '/compact' || text.startsWith('/compact ')) {
      _inputController.clear();
      setState(() => _showSlash = false);
      await _run(
        tr(context, 'chat.compact.failed'),
        () => widget.host.conversationCommands.compact(_requireSession()),
      );
      return;
    }
    // R5/AC6 closure: pauseGoal/resumeGoal are restricted commands inside a
    // side chat (the desktop hides the same UI and guards the commands).
    // The interception is disabled there, so a hand-typed `/goal …` falls
    // through as a plain message — the same shape as the `/side` alias leg.
    if (!widget.chromeless && text == '/goal pause') {
      _inputController.clear();
      setState(() => _showSlash = false);
      await _run(
        tr(context, 'chat.goal.pauseFailed'),
        () => widget.host.conversationCommands.pauseGoal(_requireSession()),
      );
      return;
    }
    if (!widget.chromeless && text == '/goal resume') {
      _inputController.clear();
      setState(() => _showSlash = false);
      await _run(
        tr(context, 'chat.goal.resumeFailed'),
        () => widget.host.conversationCommands.resumeGoal(_requireSession()),
      );
      return;
    }

    // held-queue confirmation: when inputRouting is `choice` the user
    // picks whether to clear the held queue or keep it.
    String? heldDisposition;
    final state = _state;
    if (state != null &&
        state.inputRoutingMode == 'choice' &&
        state.queueItems.isNotEmpty) {
      heldDisposition = await _askHeldQueueDisposition();
      if (heldDisposition == null) return; // cancelled
      if (!mounted) return;
    }

    setState(() {
      _sending = true;
      _uploadProgress = null;
      _showSlash = false;
      // Draft first-send surfaces "creating" from the very start: the draft
      // guard, the v4 handshake and the health gate can each stall for tens
      // of seconds BEFORE the createSession rpc runs (2026-10-27 P1).
      _progress = _sessionId == null ? tr(context, 'chat.creating') : null;
    });
    try {
      var sessionId = _sessionId;
      if (sessionId == null) {
        // A connection rebuild auto-opens the preferred workspace under an
        // open draft page; creating here would land the task in that
        // workspace instead of the one the user is looking at. Re-point the
        // bridge first; a dead end blocks the send (draft text and pending
        // attachments stay) instead of producing a wrong-workspace task.
        final draftGuard = await widget.host.ensureDraftWorkspace(
          widget.draftWorkspacePath,
        );
        if (draftGuard is! WorkspaceOpenOpened) {
          if (!mounted) return;
          // Same failure split as the task list: a cold per-workspace
          // runtime needs the "open it on the desktop" instruction, not the
          // "workspace is not open" copy. An aborted guard is not a failure
          // (link/bridge replaced mid-open): block the send without a toast.
          final key = switch (draftGuard) {
            WorkspaceOpenRuntimeNotRunning() =>
              'tasks.agentRuntimeNotRunning',
            WorkspaceOpenProviderNotReady() => 'tasks.providerNotReady',
            WorkspaceOpenUnreachable() ||
            WorkspaceOpenTransportFailure() =>
              'tasks.workspaceUnreachable',
            WorkspaceOpenOpened() || WorkspaceOpenAborted() => null,
          };
          if (key != null) _toast(tr(context, key));
          return;
        }
        if (!mounted) return;
        // 1) create the session (can take a while when the runtime warms;
        //    the "creating" progress has been up since _send began)
        // Plain text first message is sent WITH createSession (firstInput,
        // as the composer does). This avoids a send-before-subscribe
        // race where the first command can be dropped on a fresh session.
        final canUseFirstInput =
            text.isNotEmpty &&
            _pendingFiles.isEmpty &&
            // createSession's firstInput carries no conversationQuotes —
            // quotes force the follow-up sendText path instead.
            _quotes.isEmpty &&
            !text.startsWith('/goal ') &&
            heldDisposition == null;
        final workspaceId = widget.host.chatWorkspaceId;
        if (workspaceId == null || workspaceId.isEmpty) {
          throw StateError(tr(context, 'tasks.noWorkspaces.title'));
        }
        sessionId = await widget.host.conversationCommands.createSession(
          workspaceId,
          firstText: canUseFirstInput ? text : null,
          config: _buildDraftConfig(),
        );
        if (!mounted) return;
        // Anchor write source ① (spec task-registry-semantics §3.8): the
        // phone created the session, so the App is the source of truth for
        // its home workspace. The ACTIVE workspace is the target — never
        // [ChatPage.draftWorkspacePath], which may name a path the bridge
        // did not actually land on (`_openWorkspaceNow` prefers the bridge's
        // own key). The state layer canonicalizes the key.
        widget.host.anchorCreatedTask(sessionId, widget.host.workspacePath);
        // Primary visibility trigger (design 11-01 §2): the new row is
        // listed by listTaskList ~230 ms after the ack (run8), so the 0 ms
        // pull already sees it. Fire-and-forget — sending must not wait.
        // A user action is not a storm source: bypass the cadence throttle
        // (the seam still waits out a stale in-flight round before dialing).
        unawaited(widget.host.refreshTaskOverview(bypassThrottle: true));
        // The draft placeholder entry dies the moment the session exists —
        // its content continues under the session key via the debounced
        // writes, and a stale placeholder must not resurface in the next
        // new-task page (design 10-20).
        unawaited(widget.host.chatDraftStore.remove('draft.$workspaceId'));
        _sessionId = sessionId;
        _syncLastError();
        // 2) subscribe in the background — must NOT block sending
        setState(() => _progress = null);
        if (canUseFirstInput) {
          // Message already sent with the session; just display history.
          _inputController.clear();
          setState(() => _pendingFiles.clear());
          _subscribe();
          return;
        }
        // Attachments / goal commands: the follow-up command needs an active
        // subscription, so wait for it before proceeding.
        await _subscribe();
      }
      // sendGoalCommand is restricted in side chats too (R5/AC6): the prefix
      // route stays off, so the text is delivered as a plain message.
      if (!widget.chromeless && text.startsWith('/goal ')) {
        final res = await widget.host.conversationCommands.sendGoalCommand(
          sessionId,
          text.substring('/goal '.length).trim(),
          heldQueueDisposition: heldDisposition,
        );
        if (ackRejected(res)) {
          if (mounted) {
            _toast(trP(context, 'chat.send.failed', [ackReason(res)]));
          }
          return;
        }
        _inputController.clear();
        return;
      }
      List<Map<String, dynamic>>? attachments;
      if (_pendingFiles.isNotEmpty) {
        setState(() => _progress = tr(context, 'chat.attach.uploading'));
        attachments = await _uploadPending(sessionId);
        if (!mounted) return;
        setState(() => _progress = null);
        // The user removed a file mid-upload: its abort already ran and the
        // send stops here, with a notice that the message was not sent.
        if (attachments == null) {
          _toast(tr(context, 'chat.attach.sendStopped'));
          return;
        }
      }
      // Plain send: the transport classifies the outcome (queued on a
      // channel-level failure, ADR-0010; suspended on a degraded-window
      // timeout, task 11-13) and this switch maps the variants 1:1 onto the
      // former inline handling.
      final result = await widget.host.conversationCommands
          .sendTextOrQueue(
            sessionId,
            text,
            attachments: attachments,
            conversationQuotes: _quotes.isEmpty
                ? null
                : [for (final quote in _quotes) quote.toWire()],
            heldQueueDisposition: heldDisposition,
          );
      switch (result) {
        case SendTextSent():
          _inputController.clear();
          setState(() {
            _pendingFiles.clear();
            // The citations traveled with the sent message.
            _quotes.clear();
          });
        case SendTextQueued():
          // The transport already parked the message (the bar above shows
          // it); attachments cannot be present in this branch. The queue
          // item carries the quotes (R2 passthrough), and the chips stay
          // per PRD lifecycle (the message itself is still pending).
          _inputController.clear();
        case SendTextRejected(:final reason):
          if (mounted) {
            _toast(trP(context, 'chat.send.failed', [reason]));
          }
        case SendTextSuspended(:final commandId):
          // The ledger owns the retry; the chip occupies the send slot and
          // the text/attachments stay in the composer until the outcome
          // stream reports delivered (consume) or failed (keep + failure
          // copy). `SendTextQueued` above is unchanged: a queued message
          // stays in the replayable queue, never behind this chip.
          if (mounted) _armSuspendedSend(commandId, sessionId);
        case SendTextFailed(:final error):
          if (mounted) {
            _toast(trP(context, 'chat.send.failed', ['$error']));
          }
      }
    } catch (e) {
      // createSession / slash / goal / upload paths surface errors as
      // before — they do not go through sendTextOrQueue (design B).
      // Attachment uploads land here too: size-budget rejections map to the
      // oversize copy (D6), and with attachments still pending the bar gets
        // a one-tap retry (files stay in _pendingFiles by design).
        debugPrint('[chat] send failed: $e');
        if (mounted && e is CommandSuspendedException) {
          // Non-sendText entries (sendGoalCommand) have no chip: a
          // suspension notice is their whole UI, the ledger owns the rest.
          _toast(tr(context, 'chat.suspend.pending'));
        } else if (mounted) {
          final locale = localeOf(context);
          final message =
              attachmentErrorCopy('$e', locale) ??
              commandErrorCopy('$e', locale) ??
              '$e';
          // No !_sending here: the catch runs BEFORE the finally resets the
          // flag, so it would read true forever. The :1139 guard already
          // blocks concurrent re-entry — the action only fires after this
          // _send() has fully unwound.
          final canRetry = _pendingFiles.isNotEmpty;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(trP(context, 'chat.send.failed', [message])),
            action: canRetry
                ? SnackBarAction(
                    label: tr(context, 'common.retry'),
                    onPressed: () => unawaited(_send()),
                  )
                : null,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _sending = false;
          _uploadProgress = null;
          _progress = null;
        });
      }
    }
  }

  /// 「引用此段」 → isolated selection view → composer chip (task 11-13 R1).
  /// The quote never lands in the list when the runtime limits reject it
  /// (R3) — the official `chat.selections.limit.*` copy is toasted instead.
  Future<void> _openSelectionQuote(
    BuildContext context,
    String sessionId,
    String text, {
    required bool markdown,
  }) async {
    final quote = await Navigator.of(context).push<ConversationQuote>(
      zRoute((_) => SelectionQuotePage(text: text, markdown: markdown)),
    );
    if (!mounted || quote == null) return;
    // A hidden side-chat tab dropped its chips while the view was open; a
    // late confirmation must not resurrect them.
    if (widget.chromeless && !widget.isActive) return;
    final next = [..._quotes, quote];
    final errorKey = conversationQuoteLimitErrorKey(next);
    if (errorKey != null) {
      _toast(tr(this.context, errorKey));
      return;
    }
    setState(() => _quotes.add(quote));
  }

  /// Creation hook of the `/side` `/btw` interception and of the ask-in-side-
  /// chat entry (R2/R6/AC1/AC2, design §5).
  ///
  /// Runs the whole shared flow on [SideChatPort.createSideChatTab] (the
  /// state layer issues `createSelectionSideSession` + `registry.register`
  /// and notifies): re-read the tab view so the keyed container inserts the
  /// child, switch to it, then clear the composer. Both entry points converge
  /// here — the slash submit passes its trailing text, the ask dialog its
  /// typed question. A failed create toasts the operation copy and keeps the
  /// composer text (retry is one tap away; the ask dialog already closed).
  Future<void> _createSideChat({
    String? firstInput,
    bool clearComposer = true,
  }) async {
    final parentId = _sessionId;
    // Defensive: the verdict matrix already refuses drafts, and R5 leg 2
    // (no nesting) keeps a side chat's composer out of this path.
    if (parentId == null || widget.chromeless) return;
    final SideChatTab tab;
    try {
      tab = await widget.host.createSideChatTab(
        parentId,
        firstInput: firstInput,
      );
    } catch (e) {
      debugPrint('[chat] create side chat under $parentId failed: $e');
      if (!mounted) return;
      _toast(trP(context, 'tasks.opFailed', ['$e']));
      return;
    }
    if (!mounted) return;
    // The create ack notifies the host, but a host whose notification policy
    // differs must not leave the container without the child that
    // [_switchTab] is about to select.
    _syncSideTabs();
    _switchTab(tab.sessionId);
    if (clearComposer) _inputController.clear();
  }

  String _requireSession() {
    final sessionId = _sessionId;
    if (sessionId == null) throw StateError(tr(context, 'chat.noSession'));
    return sessionId;
  }

  /// Builds the createSession `config` payload: the draft picks (seeded
  /// from the global new-task defaults in initState, overridden by sheet
  /// picks) validated against the live prepareWorkspace options, plus an
  /// always-legal thought. Shared with the scheduled-send fire path so
  /// both ship identical payloads.
  Map<String, dynamic> _buildDraftConfig() => sanitizeNewTaskConfig(
    _draftConfig,
    _prep,
    explicitKeys: _draftExplicit,
  );

  Future<String?> _askHeldQueueDisposition() {
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr(context, 'chat.held.title')),
        content: Text(tr(context, 'chat.held.body')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, 'keepQueueAndSend'),
            child: Text(tr(context, 'chat.held.keep')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, 'clearQueueAndSend'),
            child: Text(tr(context, 'chat.held.clear')),
          ),
        ],
      ),
    );
  }

  /// The message list's viewport-sized render box (Listener/GestureDetector
  /// wrap the viewport exactly), or null when nothing is laid out.
  RenderBox? _listViewportBox() {
    final box = _listKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    return box;
  }

  /// Every currently-built turn group, in list order: (widget, box) — the
  /// turn navigator jump's landing/probe pass (the per-frame highlight reads
  /// the page's GlobalKey registry instead, task 11-19 step 4; the history
  /// anchor chain measures through the viewport's own element port). Only
  /// BUILT children exist here — SliverList keeps just the viewport plus its
  /// cacheExtent alive.
  List<(ChatTurnGroup, RenderBox)> _builtGroups() {
    final groups = <(ChatTurnGroup, RenderBox)>[];
    final listContext = _listKey.currentContext;
    if (listContext == null) return groups;
    void visit(Element element) {
      final widget = element.widget;
      if (widget is ChatTurnGroup) {
        final box = element.findRenderObject();
        if (widget.key != null &&
            box is RenderBox &&
            box.attached &&
            box.hasSize) {
          groups.add((widget, box));
        }
        return;
      }
      element.visitChildElements(visit);
    }

    listContext.visitChildElements(visit);
    return groups;
  }

  // ------------------------------------------------------------ sheets

  /// Quota warning (R3): the fetched plan snapshot reports exhausted or
  /// limited. The fetch happens once per page open, so the banner persists
  /// for the page's lifetime and the next open re-evaluates it against the
  /// shared poller's freshest ok snapshot.
  ///
  /// 10-24 C: the expired Start-plan shape (provider present, quota/remaining
  /// empty, `startPlanExpired:true`) carries no percentage to read, so the
  /// explicit flag lights the same banner (PRD §5 — previously silent).
  ///
  /// Scope + dismissal (11-21 quota-banner-scope): the banner only speaks
  /// for the plan that produced the snapshot (R1) and honours an in-page
  /// close (R2/R3).
  bool get _showQuotaWarning {
    final kind = _quotaWarningKind;
    return kind != null &&
        !_dismissedQuotaWarnings.contains(kind) &&
        _quotaWarningInScope;
  }

  /// The warning family the landed snapshot carries — the dismissal key.
  /// Null unless an ok snapshot reports exhausted or expired, so a non-ok
  /// phase neither shows nor clears anything.
  _QuotaWarningKind? get _quotaWarningKind {
    final view = _entitlement;
    if (view == null || view.phase != EntitlementPhase.ok) return null;
    if (view.data?['startPlanExpired'] == true) {
      return _QuotaWarningKind.expired;
    }
    return view.exhausted ? _QuotaWarningKind.exhausted : null;
  }

  /// Whether the snapshot's plan still governs the selected model (R1): the
  /// snapshot provider and the current provider share one id space
  /// (`account:*`, §18 paradigm). A missing / non-plan snapshot provider or
  /// an unknown current provider fails open — the pre-11-21 always-show
  /// behavior — so neither can hide a real warning by accident.
  bool get _quotaWarningInScope {
    final snapshotProvider = _entitlement?.resetScopeProviderId;
    if (snapshotProvider == null ||
        !snapshotProvider.startsWith('account:')) {
      return true;
    }
    final currentProvider = _sheetCurrentProviderId;
    if (currentProvider == null) return true;
    return currentProvider == snapshotProvider;
  }

  /// Whether the visible warning is the expiry form — its copy differs from
  /// the exhausted form (「额度已用尽」 would be wrong for an expiry).
  bool get _quotaExpired => _quotaWarningKind == _QuotaWarningKind.expired;

  /// Close button of the banner (R2): remember the warning kind for the rest
  /// of this page instance, so the same warning stays closed until an ok
  /// snapshot clears the memory or the family changes (R3).
  void _dismissQuotaWarning() {
    final kind = _quotaWarningKind;
    if (kind == null) return;
    setState(() => _dismissedQuotaWarnings.add(kind));
  }

  Future<void> _loadEntitlement() async {
    try {
      final view = await widget.host.entitlementSnapshot();
      // The Start-plan auto switch needs the entitled provider set at the
      // same moment (design 10-24 §3). A failed read is null = entitlement
      // unknown, and the auto switch declines to judge.
      Set<String>? entitledIds;
      try {
        entitledIds = await widget.host.entitledProviderIds();
      } catch (_) {
        entitledIds = null;
      }
      if (!mounted) return;
      setState(() {
        _entitlement = view;
        _entitledProviderIds = entitledIds;
        // 11-21 R3: a landed ok snapshot that raises no warning is the only
        // event that clears the close memory. A notConfigured/error refresh
        // keeps it, so a transient failure cannot revive a closed banner.
        if (view.phase == EntitlementPhase.ok && _quotaWarningKind == null) {
          _dismissedQuotaWarnings.clear();
        }
      });
      // The reset scope rides the snapshot (injected by the session's
      // entitlementSnapshot); this plain refresh picks the pools up — a
      // no-op without a provider id (the banner action never shows).
      unawaited(widget.host.quotaResetController.refresh());
      _maybeAutoSwitchStartPlan();
    } catch (_) {
      // Gateways may reject; the banner then stays hidden and the chat is
      // not disturbed.
    }
  }

  /// One-shot Start-plan auto switch (design 10-24 §4, PRD §1-6): judge the
  /// last entitlement snapshot against the live session's current model and
  /// switch to an entitled coding plan when the Start plan is spent,
  /// expired, or no longer entitled.
  ///
  /// Called from every readiness edge of the page-open path —
  /// [_loadEntitlement] (snapshot), [_loadPrep] (model options) and the
  /// live snapshot's config — because the three async loads land in no
  /// fixed order. The guard below keeps repeated calls free.
  void _maybeAutoSwitchStartPlan() {
    if (!mounted) return;
    final sessionId = _sessionId;
    if (sessionId == null || sessionId.isEmpty) return; // draft: never
    if (_autoSwitched.contains(sessionId)) return;
    final view = _entitlement;
    final state = _state;
    final prep = _prep;
    if (view == null || state == null || prep == null) return;
    final provider = state.config?['provider'];
    final plan = StartPlanAutoSwitch.evaluate(
      view: view,
      entitledIds: _entitledProviderIds,
      currentProviderId: provider is String ? provider : null,
      currentModelId: state.currentModel,
      modelOptions: prep.option('model')?.options ?? const [],
    );
    if (plan == null) return;
    if (!_autoSwitched.add(sessionId)) return;
    unawaited(_runStartPlanAutoSwitch(plan));
  }

  Future<void> _runStartPlanAutoSwitch(StartPlanSwitchPlan plan) async {
    final switched = await switchModel(plan.targetOption, closeSheet: false);
    if (!mounted || !switched) return;
    _toast(trP(context, 'chat.quota.autoSwitched', [
      plan.targetOption.modelProviderName ?? plan.targetOption.name,
    ]));
  }

  /// The live snapshot's config lands after [_subscribe] resolves, so a
  /// page-open hook can run before there is any current provider to judge.
  /// Re-run once on the first frame that carries one, then detach.
  void _autoSwitchWhenConfigReady() {
    final state = _handle?.state;
    if (state == null || state.config == null) return;
    state.removeListener(_autoSwitchWhenConfigReady);
    _maybeAutoSwitchStartPlan();
  }

  /// Provider-change edge of the quota banner's scope check (11-21 R4).
  /// Both the accepted switch's optimistic patch and an authoritative config
  /// frame arrive as notifies; only a provider string that actually moved
  /// earns a rebuild, so token streaming stays untouched.
  void _onQuotaProviderChanged() {
    final provider = _sheetCurrentProviderId;
    if (provider == _observedQuotaProvider) return;
    _observedQuotaProvider = provider;
    if (mounted) setState(() {});
  }

  /// Banner「使用重置券」入口 removed (PRD: the sheet is the single
  /// reset entry) — the dialog + success chain live in [_showResetDialog].
  /// [resettable] comes from the EntitlementView projection
  /// (`resettablePools`, see the usage sheet), so the dialog lists exactly
  /// the pools the row credited.
  Future<void> _showResetDialog(Set<String> resettable) async {
    final type = await showQuotaResetDialog(
      context,
      controller: widget.host.quotaResetController,
      resettable: resettable,
    );
    if (!mounted || type == null) return;
    _toast(tr(context, 'usage.reset.success'));
    // The controller's success chain force-refreshed the poller; re-read
    // it so the exhausted banner flips immediately.
    await _loadEntitlement();
  }

  /// Provider id of the model the config sheet treats as currently selected
  /// (the entitlement filter's exemption, design 10-24 §3): the draft pick's
  /// provider segment, else the live session config's provider. Null when
  /// nothing is selected. The quota banner's scope check (11-21 R1) uses the
  /// same reading, so the page has one current-provider definition.
  String? get _sheetCurrentProviderId {
    if (_sessionId == null || _sessionId!.isEmpty) {
      final draftModel = _draftConfig['model'] ?? '';
      if (draftModel.isEmpty) return null;
      final (provider, _) = _splitModelValue(draftModel);
      return provider.isEmpty ? null : provider;
    }
    final provider = _state?.config?['provider'];
    return provider is String && provider.isNotEmpty ? provider : null;
  }

  Future<void> _showModelSheet() async {
    // PRD 09-19: sessions created with an empty default model config can
    // ship no usable model options from prepareWorkspace — fetch the
    // model-provider catalog as the sheet's fallback selector data. Normal
    // sessions (options present) never trigger the extra RPC.
    var catalog = const <Map<String, dynamic>>[];
    final modelOption = _prep?.option('model');
    if (modelOption == null || modelOption.options.isEmpty) {
      catalog = await widget.host.modelProviderCatalog();
    }
    // Design 10-24 §4: the sheet is stateless, so the page prefetches the
    // entitled provider ids it filters account groups by. A failed read is
    // null = entitlement unknown → no filtering (PRD §3) and it never
    // blocks the sheet from opening.
    Set<String>? entitledIds;
    try {
      entitledIds = await widget.host.entitledProviderIds();
    } catch (_) {
      entitledIds = null;
    }
    if (!mounted) return;
    showZSheet(
      context,
      isScrollControlled: true,
      // The sheet is a Stateless snapshot of the page's draft config;
      // without this wrapper a draft model pick updates `_draftConfig` but
      // the open sheet keeps rendering the pre-pick thought table until
      // closed and reopened.
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) => _ModelModeSheet(
          conversation: widget.host,
          state: _state,
          prep: _prep,
          sessionId: _sessionId,
          providerCatalog: catalog,
          draftConfig: _draftConfig,
          entitledIds: entitledIds,
          currentProviderId: _sheetCurrentProviderId,
          onDraftChange: (key, value) {
            setState(() {
              _draftConfig[key] = value;
              _draftExplicit.add(key);
            });
            // Rebuild the open sheet in place so the thought/mode sections
            // follow the fresh draft pick (no close-reopen needed).
            setSheetState(() {});
          },
          onSwitchIssued: (record) => _lastSwitch = record,
          onSwitchModel: switchModel,
        ),
      ),
    );
  }

  /// Slash entries = builtin/custom commands from prepareWorkspace plus the
  /// desktop's skills (`$name`) and subagents (`@name`). Official `/`
  /// capability panel merges [commands, skills, subagents], so subagents
  /// moved here out of the `@` mention panel. The synthesis lives in
  /// [buildSlashItems] — shared with the task-search page's actions tab.
  ///
  /// The builtin side-chat aliases (`/side`, `/btw`) never come from
  /// `prepareWorkspace`'s command list — they are injected here, and only
  /// where they can execute (an existing conversation's composer, never a
  /// side chat; see [buildSlashItems]'s `sideChatDescription`).
  List<SlashItem> get _slashItems => buildSlashItems(
        commands: _prep?.slashCommands,
        skills: _skills,
        subagents: _subagents,
        sideChatDescription: _sideChatAliasesVisible
            ? tr(context, 'chat.slash.app.side.description')
            : null,
      );

  /// R1/R5: `/side` and `/btw` are offered only in an existing
  /// conversation's composer — a draft would hit the first-message guard
  /// (dead end), and a side chat itself must not offer nesting.
  bool get _sideChatAliasesVisible => _sessionId != null && !widget.chromeless;

  /// Dedicated skill picker so skills are one tap away (no `/` guessing).
  void _openSkillsPicker() {
    showZSheet<void>(
      context,
      useRootNavigator: false,
      builder: (context) => _SkillsPickerSheet(
        skills: _skills,
        loading: _skillsLoading,
        onSelect: (skill) {
          _insertAtCursor('\$${skill.name}');
          Navigator.of(context).pop();
          setState(() => _showSlash = false);
        },
        onRefresh: _loadPrep,
      ),
    );
  }

  /// The workspace's `workflow` slash command name (official add-workflow
  /// visibility condition: a `/workflow` command exists in slashCommands) —
  /// null hides the add-context 工作流 item.
  String? _workflowCommandName() {
    for (final c in _prep?.slashCommands ?? const <SlashCommand>[]) {
      if (c.name == 'workflow') return c.name;
    }
    return null;
  }

  /// Writes [insert] at the composer cursor (or replaces the selection),
  /// adding a leading space when the preceding character is not whitespace
  /// (official Xet spacer rule) and one trailing space.
  void _insertAtCursor(String insert) {
    final value = _inputController.value;
    final sel = value.selection;
    final start = sel.isValid ? sel.start : value.text.length;
    final end = sel.isValid ? sel.end : value.text.length;
    final needsSpace =
        start > 0 && !RegExp(r'\s').hasMatch(value.text.substring(start - 1, start));
    final prefix = needsSpace ? ' ' : '';
    final next = value.text.replaceRange(start, end, '$prefix$insert ');
    _inputController.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(
        offset: start + prefix.length + insert.length + 1,
      ),
    );
  }

  /// Manual `@` mention panel (add-context footer shortcut / tool entry).
  Future<void> _openMentionPanel() async {
    final entry = await showMentionSheet(context, widget.host);
    if (!mounted || entry == null) return;
    _insertAtCursor(entry.insert);
  }

  /// Add-context panel (official ＋ / `chat.composer.actionMenu`, design D4):
  /// 附件/目标/工作流 + 文件/会话 pickers + the `@`/`$` footer shortcuts.
  Future<void> _openAddContextMenu() async {
    final result = await showAddContextSheet(
      context,
      workspaceContext: widget.host,
      isDraft: _sessionId == null,
      workflowCommand: _workflowCommandName(),
    );
    if (!mounted || result == null) return;
    switch (result.action) {
      case AddContextAction.attach:
        await _pickFiles();
      case AddContextAction.mention:
        await _openMentionPanel();
      case AddContextAction.skills:
        _openSkillsPicker();
      case null:
        final insert = result.insert;
        if (insert != null) _insertAtCursor(insert);
    }
  }

  /// Usage sheet (R7): one fresh entitlement fetch per open feeds the limit
  /// columns and the reset countdown; the sheet then renders that snapshot
  /// without polling.
  Future<void> _showUsageSheet() async {
    final state = _state;
    if (state == null) return;
    final controller = widget.host.quotaResetController;
    unawaited(controller.refresh());
    await _loadEntitlement();
    if (!mounted) return;
    showZSheet(
      context,
      isScrollControlled: true,
      builder: (context) => _UsageSheet(
        state: state,
        entitlement: _entitlement,
        controller: controller,
        onUseReset: _showResetDialog,
      ),
    );
  }

  /// Background-task management sheet (single entry, three partitions:
  /// 终端/工作流/子智能体). Anchored to the chat route's navigator
  /// (`useRootNavigator: false`) so it stays inside the dual-pane chat pane
  /// (chat-conventions §6).
  ///
  /// Opening it is also the R4 "seen it" action: the completed-activity
  /// watermark snaps to the current count, so the pill stops prompting as
  /// soon as the user reaches the management surface.
  void _showBackgroundWorksSheet() {
    final state = _state;
    if (state == null || !mounted) return;
    _dismissedCompletedCount = state.completedActivityCount;
    _dismissedSummaryAt = state.activitySummaryDismissed?['at'];
    _endedMemory.markSeen(state);
    setState(() {});
    showZSheet<void>(
      context,
      useRootNavigator: false,
      isScrollControlled: true,
      builder: (sheetContext) => _BackgroundWorksSheet(
        state: state,
        conversation: widget.host,
        actions: _actions,
        feed: _feed,
        confirmWindow: widget.turnFooterConfirmWindow,
      ),
    );
  }

  /// Unread completed-activity count for the status strip (R4, design
  /// 11-24 §5.2), with the local watermark kept in sync on every build:
  /// 1. a desktop `activitySummaryDismissed.at` change (a new real user
  ///    message landed) marks everything up to the current count as seen;
  /// 2. zero completed activities reset the watermark;
  /// 3. a falling count clamps the watermark (never prompt for a count the
  ///    desktop already shrank past).
  int _unreadCompletedCount(ConversationState state) {
    final completed = state.completedActivityCount;
    final summaryAt = state.activitySummaryDismissed?['at'];
    if (summaryAt != _dismissedSummaryAt) {
      _dismissedSummaryAt = summaryAt;
      if (summaryAt != null) {
        _dismissedCompletedCount = completed;
      } else if (completed == 0) {
        _dismissedCompletedCount = 0;
      } else if (completed < _dismissedCompletedCount) {
        _dismissedCompletedCount = completed;
      }
    } else if (completed == 0) {
      _dismissedCompletedCount = 0;
    } else if (completed < _dismissedCompletedCount) {
      _dismissedCompletedCount = completed;
    }
    return completed > _dismissedCompletedCount ? completed : 0;
  }

  /// Whether the workspace-hook review entry shows (R4, design 11-24 §4):
  /// the snapshot admits a pending review, the user has not dismissed that
  /// `sessionId:bundleDigest` pair, and a review request was not rejected.
  /// Missing `workspaceIdentity` is the known gap — the entry then stays
  /// hidden (official would fall back to the workspace scope).
  bool _workspaceHookEntryVisible(ConversationState? state) {
    final sessionId = _sessionId;
    if (state == null || sessionId == null || _hookReviewRequestRejected) {
      return false;
    }
    final admission = state.workspaceHookAdmission;
    if (admission == null || admission.pendingCount <= 0) return false;
    return !_dismissedHookReviews
        .contains('$sessionId:${admission.bundleDigest}');
  }

  /// Hook-review prompt sheet (R4): body copy carries the pending count;
  /// the two actions are dismiss (remembered locally) and review (asks the
  /// desktop, which answers with a new `workspaceHookReview` interaction
  /// that [_HookReviewCard] renders).
  void _showWorkspaceHookSheet() {
    final state = _state;
    final sessionId = _sessionId;
    if (state == null || sessionId == null || !mounted) return;
    final admission = state.workspaceHookAdmission;
    if (admission == null) return;
    showZSheet<void>(
      context,
      useRootNavigator: false,
      isScrollControlled: true,
      builder: (sheetContext) => _WorkspaceHookSheet(
        pendingCount: admission.pendingCount,
        onDismiss: () {
          Navigator.of(sheetContext).pop();
          setState(
            () => _dismissedHookReviews
                .add('$sessionId:${admission.bundleDigest}'),
          );
        },
        onReview: () {
          Navigator.of(sheetContext).pop();
          unawaited(_requestWorkspaceHookReview(sessionId, admission));
        },
      ),
    );
  }

  /// Sends `requestWorkspaceHookReview`; a rejected ack hides the entry for
  /// the rest of the session and surfaces [chat.hookPending.failed].
  /// Transport failures only log (official `.catch(warn)`), except a ledger
  /// suspension — the ledger owns the retry there and the pending copy
  /// surfaces instead (same as [_HookReviewCardState._trust]); the entry
  /// stays shown.
  Future<void> _requestWorkspaceHookReview(
    String sessionId,
    WorkspaceHookAdmission admission,
  ) async {
    try {
      final ack =
          await widget.host.conversationCommands.requestWorkspaceHookReview(
        sessionId,
        workspaceIdentity: admission.workspaceIdentity,
        bundleDigest: admission.bundleDigest,
      );
      if (!mounted) return;
      if (ack is Map && ack['status'] == 'rejected') {
        setState(() => _hookReviewRequestRejected = true);
        _toast(tr(context, 'chat.hookPending.failed'));
      }
    } catch (e) {
      debugPrint('[chat] requestWorkspaceHookReview: $e');
      if (e is CommandSuspendedException && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr(context, 'chat.suspend.pending'))),
        );
      }
    }
  }

  Future<void> _showPlansSheet() async {
    final sessionId = _sessionId;
    if (sessionId == null) return;
    try {
      final plans = await widget.host.conversationCommands.plans(sessionId);
      if (!mounted) return;
      showZSheet(
        context,
        builder: (context) =>
            JsonSheet(title: tr(context, 'chat.plans'), data: plans),
      );
    } catch (e) {
      _toast(trP(context, 'chat.plans.failed', ['$e']));
    }
  }

  /// "更多" menu actions for the session itself.
  Future<void> _renameSession() async {
    final sessionId = _sessionId;
    if (sessionId == null) return;
    final controller = TextEditingController(text: widget.title);
    final text = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr(context, 'chat.more.rename')),
        content: TextField(
          controller: controller,
          maxLines: 1,
          decoration: InputDecoration(
            hintText: tr(context, 'chat.more.rename.hint'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(tr(context, 'devices.add.cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: Text(tr(context, 'chat.more.rename.save')),
          ),
        ],
      ),
    );
    controller.dispose();
    if (text == null || text.isEmpty || !mounted) return;
    await _run(
      tr(context, 'chat.op.failed.generic'),
      () => widget.host.renameTask(sessionId, text),
    );
  }

  void _copySessionId() {
    final sessionId = _sessionId;
    if (sessionId == null) return;
    Clipboard.setData(ClipboardData(text: sessionId));
    _toast(tr(context, 'chat.more.idCopied'));
  }

  void _copyWorkspacePath() {
    final path = widget.host.workspacePath;
    if (path == null || path.isEmpty) {
      _toast(tr(context, 'chat.more.noPath'));
      return;
    }
    Clipboard.setData(ClipboardData(text: path));
    _toast(tr(context, 'chat.more.pathCopied'));
  }

  /// 复制任务路径 (D2): the session file path, constructed exactly like the
  /// desktop's own `getTaskSessionFilePath` (F2: pure
  /// `` `${workspacePath}/${taskId}.zcode-session` `` — no RPC needed, both
  /// fields are already on the wire data ZGo holds).
  void _copyTaskPath() {
    final sessionId = _sessionId;
    final ws = widget.host.workspacePath;
    if (sessionId == null || ws == null || ws.isEmpty) {
      _toast(tr(context, 'chat.more.noPath'));
      return;
    }
    final sep = ws.endsWith('/') || ws.endsWith('\\') ? '' : '/';
    Clipboard.setData(ClipboardData(text: '$ws$sep$sessionId.zcode-session'));
    _toast(tr(context, 'chat.more.pathCopied'));
  }

  /// 复制日志路径 (D2): desktop-local path, only reachable via the
  /// zcode-task `getTaskNativeSessionLogFile` RPC (F2). Any failure (bridge
  /// down / older desktop without the method / null path) degrades to the
  /// no-path toast — never an error surface.
  Future<void> _copyLogPath() async {
    final sessionId = _sessionId;
    if (sessionId == null) return;
    try {
      final res = await widget.host.taskNativeSessionLogFile(sessionId);
      if (!mounted) return;
      final path = res is Map ? res['path'] as String? : null;
      if (path == null || path.isEmpty) {
        _toast(tr(context, 'chat.more.noLogPath'));
        return;
      }
      Clipboard.setData(ClipboardData(text: path));
      _toast(tr(context, 'chat.more.logCopied'));
    } catch (e) {
      debugPrint('[chat] copyLogPath: $e');
      if (mounted) _toast(tr(context, 'chat.more.noLogPath'));
    }
  }

  void _copyTaskLink() {
    final sessionId = _sessionId;
    final base = widget.host.remoteUrl;
    if (sessionId == null || base == null || base.isEmpty) {
      _toast(tr(context, 'chat.more.noLink'));
      return;
    }
    final uri = Uri.parse(base);
    final link = uri
        .replace(
          queryParameters: {...uri.queryParameters, 'session': sessionId},
        )
        .toString();
    Clipboard.setData(ClipboardData(text: link));
    _toast(tr(context, 'chat.more.linkCopied'));
  }

  /// `availability[key].allowed` mirrored for the page's own entries
  /// (task 11-24 R3): absent state or unknown key reads allowed, exactly like
  /// [ConversationState.isActionAllowed]. The desktop's guard stays the
  /// authority — this only greys the button it would refuse anyway.
  bool _actionAllowed(String actionKey) {
    final state = _state;
    return state == null || state.isActionAllowed(actionKey);
  }

  /// The "更多" dropdown actions (second header row).
  void _onMoreMenu(String action) {
    final sessionId = _sessionId;
    switch (action) {
      case 'restart':
        if (sessionId != null) unawaited(_restartRuntime());
      case 'rename':
        _renameSession();
      case 'pin':
        if (sessionId != null) {
          final target = !_pinned;
          _run(
            tr(context, 'chat.op.failed.generic'),
            () => widget.host.setTaskPinned(sessionId, target),
          );
          setState(() => _pinned = target);
        }
      case 'archive':
        if (sessionId != null) {
          _run(
            tr(context, 'chat.op.failed.generic'),
            () => widget.host.setTaskArchived(sessionId, true),
          );
        }
      case 'unread':
        if (sessionId != null) {
          _run(
            tr(context, 'chat.op.failed.generic'),
            () => widget.host.setTaskUnread(sessionId, true),
          );
        }
      case 'copyPath':
        _copyWorkspacePath();
      case 'copyTaskPath':
        _copyTaskPath();
      case 'copyLogPath':
        _copyLogPath();
      case 'copyId':
        _copySessionId();
      case 'copyLink':
        _copyTaskLink();
      case 'compact':
        if (sessionId != null) {
          _run(
            tr(context, 'chat.compact.failed'),
            () => widget.host.conversationCommands.compact(sessionId),
          );
        }
      case 'usage':
        _showUsageSheet();
      case 'plans':
        _showPlansSheet();
      case 'extensions':
        _showExtensionStatus();
      case 'deleteSession':
        if (sessionId != null) {
          _deleteSession(sessionId);
        }
    }
  }

  /// Read-only extension status of the active workspace. The manage entry
  /// closes this sheet and pushes the same overview the device menu uses,
  /// with `deviceLabel: null` so it reads as the current device.
  void _showExtensionStatus() {
    final host = widget.host;
    if (host is! ExtensionCatalogHost || !mounted) return;
    final extHost = host as ExtensionCatalogHost;
    showZSheet<void>(
      context,
      useRootNavigator: false,
      isScrollControlled: true,
      builder: (sheetContext) => zSheetScaffold(
        sheetContext,
        child: ExtensionStatusSheet(
          host: extHost,
          onManage: () {
            Navigator.of(sheetContext).pop();
            Navigator.of(context).push(
              zRoute((_) => ExtensionPanelsPage(
                    host: extHost,
                    deviceLabel: null,
                  )),
            );
          },
        ),
      ),
    );
  }

  /// Delete confirmation (tasks.action.delete*): the task is removed
  /// from the workspace and records cannot be recovered. Routing mirrors the
  /// task list's C1/D4 delete (task_list_page `_deleteTaskDialog`): the
  /// registry write goes through [TaskMetaPort.deleteTask] — deleteSession
  /// never touches tasks-index, a "deleted" row would resurrect through the
  /// relay overview / bootstrap / reseed paths — and a registry-external
  /// draft row (resolve misses, isTaskResolveFailure) falls back ONCE to the
  /// V4 `deleteSession` command. The page pops only on a real delete
  /// ([_ackOk] mirrors `_run`'s failure verdict); the failure toast is
  /// already `_run`'s, so a failed RPC stays on the chat page.
  Future<void> _deleteSession(String sessionId) async {
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogCtx) => AlertDialog(
        title: Text(tr(dialogCtx, 'tasks.action.deleteTitle')),
        content: Text(
          trP(dialogCtx, 'tasks.action.deleteDesc', [
            widget.title.isNotEmpty ? widget.title : sessionId,
          ]),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, false),
            child: Text(tr(dialogCtx, 'common.cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogCtx).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(dialogCtx, true),
            child: Text(tr(dialogCtx, 'tasks.action.delete')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    var deleted = false;
    await _run(
      tr(context, 'chat.op.failed.generic'),
      // Returns the winning ack so `_run`'s verdict branch sees it (a
      // failed ack must toast, not just refuse the pop): [_ackOk] gates
      // the pop on the same envelope.
      () async {
        try {
          final res = await widget.host.deleteTask(sessionId);
          deleted = _ackOk(res);
          return res;
        } catch (e) {
          if (!isTaskResolveFailure(e)) rethrow;
          final res =
              await widget.host.conversationCommands.deleteSession(sessionId);
          deleted = _ackOk(res);
          return res;
        }
      },
    );
    // A chromeless tab must never pop the route itself: the host page owns
    // the tab, so a delete inside a tab only ends that tab's content (the
    // host prunes it from the container). Popping here would tear down the
    // whole chat page — M0-b spike B1/B2, which is why embedded's "hide the
    // leading" was never enough.
    if (deleted && mounted && !widget.chromeless) {
      Navigator.of(context).maybePop();
    }
  }

  /// Mirrors `_run`'s success verdict for one RPC answer: a Map ack whose
  /// `status` is neither `accepted` nor `noop` is a failure; anything else —
  /// including answers without an ack envelope (the zcode-task
  /// `deleteTask` result) — counts as done.
  static bool _ackOk(dynamic res) =>
      res is! Map ||
      res['status'] == null ||
      res['status'] == 'accepted' ||
      res['status'] == 'noop';

  /// Menu order: pin toggle / rename / archive / unread, then 「重启任务」
  /// (official 4.0.0 order: after 标记未读, before the copy group), then the
  /// copy actions (official 06 order: 复制路径 / 复制任务路径 / 复制日志
  /// 路径 / 复制会话 ID); client-only extras (link, compact, usage, plans)
  /// trail.
  List<PopupMenuEntry<String>> _moreMenuItems(BuildContext context) => [
    _menuItem(
      'pin',
      ZSymbols.push_pin,
      _pinned ? 'chat.more.unpin' : 'chat.more.pin',
    ),
    _menuItem('rename', ZSymbols.edit, 'chat.more.rename'),
    _menuItem('archive', ZSymbols.archive, 'chat.more.archive'),
    _menuItem('unread', ZSymbols.mark_email_unread, 'chat.more.unread'),
    // Draft pages have no session runtime to restart (the official hook
    // resolves false on an empty sessionId); every opened session keeps the
    // entry mounted, disabled while the link is unusable or a restart runs.
    if (_sessionId != null) _restartMenuItem(),
    const PopupMenuDivider(),
    _menuItem('copyPath', ZSymbols.folder_copy, 'chat.more.copyPath'),
    _menuItem('copyTaskPath', ZSymbols.description, 'chat.more.copyTaskPath'),
    _menuItem('copyLogPath', ZSymbols.article, 'chat.more.copyLogPath'),
    _menuItem('copyId', ZSymbols.tag, 'chat.more.copyId'),
    const PopupMenuDivider(),
    _menuItem('copyLink', ZSymbols.link, 'chat.more.copyLink'),
    _menuItem(
      'compact',
      ZSymbols.compress,
      'chat.more.compact',
      enabled: _actionAllowed('compact'),
    ),
    _menuItem('usage', ZSymbols.query_stats, 'chat.more.usage'),
    _menuItem('plans', ZSymbols.checklist, 'chat.more.plans'),
    if (widget.host is ExtensionCatalogHost)
      _menuItem('extensions', ZSymbols.extension, 'chat.more.extensions'),
    const PopupMenuDivider(),
    _menuItem('deleteSession', ZSymbols.delete, 'tasks.action.delete'),
  ];

  /// 「重启任务」 entry (task 11-24 R4): official 4.0.0 shows it on every
  /// opened session (even a running one) and disables it while offline or a
  /// restart is in flight (`disabled: A || x`); the in-flight label is the
  /// official `taskList.restarting` (「正在重启任务…」).
  PopupMenuItem<String> _restartMenuItem() {
    final offline =
        widget.host.status != DeviceStatus.connected || widget.host.kicked;
    final busy = _restartingRuntime;
    return PopupMenuItem(
      value: 'restart',
      enabled: !offline && !busy,
      child: Row(
        children: [
          Icon(ZSymbols.autorenew, size: 18),
          const SizedBox(width: 8),
          Text(tr(context, busy ? 'chat.more.restarting' : 'chat.more.restart')),
        ],
      ),
    );
  }

  /// Message list gutter; [_compensateAnchor] lands the pinned state on the
  /// true content end, which sits this far above the viewport bottom.
  static const EdgeInsets _listPadding = EdgeInsets.fromLTRB(16, 8, 16, 8);

  /// Content column: messages cap at 848px, the composer at 864px,
  /// centered inside the pane. On narrow screens they simply fill.
  static const double _kMessageColumnWidth = 848;
  static const double _kComposerColumnWidth = 864;

  /// Keyboard-occupied viewport (R2 10-16): ceiling for the pre-list banner
  /// run. The IME shrinks the body by its full inset; with the header row
  /// already folded, an unbounded run here is what could still push the
  /// fixed stack (banners + composer) past the body height — a RenderFlex
  /// overflow the shrunken viewport must scroll instead. Sized so the run
  /// still shows whole single banners (error bar ~64, quota warning ~110,
  /// off-peak card ~72) while two-plus stacked ones start scrolling.
  static const double _kBannerRunMaxHeight = 200;

  Widget _contentCol(Widget child, {double maxWidth = _kMessageColumnWidth}) {
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: SizedBox(width: double.infinity, child: child),
      ),
    );
  }

  /// Cached grouping of [ConversationState.rows] (see [_groupedRowRefs]).
  /// Row maps are immutable by contract (chat-conventions §9): when every
  /// row instance is the one the cache was built from, the grouping is
  /// reused verbatim — no repair pass, no partition, no allocation.
  List<List<Map<String, dynamic>>> _groupedRowsFor(ConversationState state) {
    final rows = state.rows;
    final refs = _groupedRowRefs;
    if (refs != null && _sameRowRefs(refs, rows)) return _groupedRows;
    final groups = groupChatRows(rows);
    _groupedRowRefs = List<Map<String, dynamic>>.of(rows);
    _groupedRows = groups;
    debugGroupingComputations++;
    // Drop cached group widgets whose turn left the window (row.removed /
    // retry truncation): the instance references the old row maps, which
    // must not outlive the state's rows.
    if (_groupWidgetCache.isNotEmpty) {
      final liveIds = <int>{
        for (final group in groups)
          if (group.first['rowId'] is num)
            (group.first['rowId'] as num).toInt(),
      };
      _groupWidgetCache.removeWhere((rowId, _) => !liveIds.contains(rowId));
    }
    return groups;
  }

  /// Element-wise reference compare, tail-first: wire deltas land at the
  /// tail, so a changed frame bails out on the first or second compare. The
  /// unchanged frame pays the full scan — a pointer walk, no allocation.
  static bool _sameRowRefs(
    List<Map<String, dynamic>> a,
    List<Map<String, dynamic>> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = a.length - 1; i >= 0; i--) {
      if (!identical(a[i], b[i])) return false;
    }
    return true;
  }

  /// Drops the reusable [ChatTurnGroup] instances when data they read from
  /// outside the rows changes: the session (a different conversation), the
  /// running flag (user bubbles' rewind disabled state) and — only when a
  /// cached group reads the workflow mirror ([groupReadsWorkflowRuns]: a
  /// workflow tool row, or a workflow-launch control header whose digest
  /// renders the run card) — the live mirror family the card dispatch
  /// reads. Clearing only drops widget instances; the inner group memo
  /// decides whether the body itself must rebuild.
  void _syncGroupWidgetCache(ConversationState state) {
    if (_groupWidgetCacheSession != _sessionId ||
        state.isRunning != _groupWidgetCacheRunning ||
        state.sawRowActions != _groupWidgetCacheSawRowActions ||
        (_groupWidgetCacheWorkflowSensitive &&
            !identical(state.workflowRuns, _groupWidgetCacheWorkflowRuns))) {
      _groupWidgetCache.clear();
      _groupWidgetCacheWorkflowSensitive = false;
    }
    _groupWidgetCacheSession = _sessionId;
    _groupWidgetCacheRunning = state.isRunning;
    _groupWidgetCacheSawRowActions = state.sawRowActions;
    _groupWidgetCacheWorkflowRuns = state.workflowRuns;
  }

  /// The group widget for one turn: the cached instance when every input is
  /// unchanged ([ChatTurnGroup.sameInputs]), otherwise the fresh candidate
  /// (which then becomes the cache entry).
  ChatTurnGroup _groupWidget(int rowId, ChatTurnGroup candidate) {
    final cached = _groupWidgetCache[rowId];
    if (cached != null && ChatTurnGroup.sameInputs(cached, candidate)) {
      return cached;
    }
    _groupWidgetCache[rowId] = candidate;
    if (!_groupWidgetCacheWorkflowSensitive &&
        groupReadsWorkflowRuns(candidate.rows)) {
      _groupWidgetCacheWorkflowSensitive = true;
    }
    return candidate;
  }

  /// The message stream itself — the layer the jump-to-bottom control floats
  /// over (see [build]).
  Widget _messageList(BuildContext context, ConversationState? state) {
    if (state == null) {
      if (_sessionId == null) {
        return Center(
          child: Text(
            tr(context, 'chat.draftHint'),
            style: TextStyle(color: ZInk.faint(context)),
          ),
        );
      }
      // Subscribe still pending (no ack → no state): keep the spinner, but
      // surface bridge degradation and — after a few seconds — admit the
      // wait: the ack latency is unbounded (desktop hydration), and a bare
      // spinner reads as frozen (internal-task).
      return Center(child: _LoadingPlaceholder(degraded: _bridgeDegraded()));
    }
    if (!state.ready) return const Center(child: CircularProgressIndicator());
    // The shrink-follow listener rides the list subtree only (see
    // [_onListMetrics]) — the floating status strip's scrollable lives in a
    // sibling Stack branch whose notifications can't bubble into it.
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: _onListMetrics,
      child: AnimatedBuilder(
        animation: state,
        builder: (context, _) {
          _syncGroupWidgetCache(state);
          final groups = _groupedRowsFor(state);
          // D9 anchor plan: interactions anchored into the held window
          // render after their turn group (below); the bottom strip's
          // _PendingInteractions excludes the same ids.
          final anchorPlan = anchoredInteractionPlan(
            groups,
            state.pendingInteractions,
          );
          final itemCount = groups.length + (state.canLoadOlder ? 1 : 0);
          // The pill tail closes the list after the newest group.
          final pillTailIndex = itemCount;

          // One shared agent-subagent table per build pass (R5/D4): every
          // visible Agent group gets the SAME map instance (the page-level
          // memo key), and the two-slot snapshot cache validates it once,
          // not once per group.
          Map<int, Map<String, dynamic>>? agentIndex;
          if (groups.isEmpty && !state.canLoadOlder) {
            // Empty conversation — or the shell-session start-failure card
            // (design 09-25 D1/D2). The gate reads the task displayStatus
            // view, which refreshes on the gateway's notifier, not on
            // [state] — hence the double-listen (Listenable.merge).
            return Column(
              children: [
                Expanded(
                  child: AnimatedBuilder(
                    animation: Listenable.merge([state, widget.host]),
                    builder: (context, _) => _emptyOrStartFailed(context, state),
                  ),
                ),
                // No list tail here to carry them: the pills ride under the
                // empty view instead.
                Builder(builder: (context) => _statusPills(context, state)),
              ],
            );
          }
          return _contentCol(
            NotificationListener<ScrollNotification>(
              onNotification: _onListScroll,
              // ListenableBuilder: the viewport's gate and anchor-cache
              // flips rebuild the ListView shell (spinner + scrollCacheExtent)
              // without touching the rows.
              child: ListenableBuilder(
                listenable: _viewport,
                builder: (context, _) {
                  final cacheExtent =
                      _viewport.anchorCacheExtent ?? _jumpCacheExtent;
                  // Prepend veil (round 21) + frozen frame (round 24): the
                  // veil hides only the PAINT — layout and the anchor
                  // measurement run normally underneath, so the measured
                  // landing happens off-screen. The frozen capture of the
                  // last pre-prepend frame is drawn OVER the veil: the same
                  // pixels stand still until the landing lifts it — no blank
                  // flash, no wrong-guess frame.
                  return TranscriptVeil(
                    viewport: _viewport,
                    child: ListView.builder(
                      key: _listKey,
                      controller: _scrollController,
                      scrollCacheExtent: cacheExtent == null
                          ? null
                          : ScrollCacheExtent.pixels(cacheExtent),
                      // Top rubber-band only while older history exists;
                      // flipping to null restores the platform clamp (no
                      // pull, no trigger).
                      physics: state.canLoadOlder
                          ? const TopRubberBandPhysics()
                          : null,
                      padding: _listPadding,
                      itemCount: pillTailIndex + 1,
                      itemBuilder: (context, index) {
                        if (index == pillTailIndex) {
                          return Builder(
                            key: _pillTailKey,
                            builder: (context) => _statusPills(context, state),
                          );
                        }
                        if (state.canLoadOlder && index == 0) {
                          return Center(
                            child: TextButton.icon(
                              onPressed: _viewport.loadingOlder
                                  ? null
                                  : _viewport.loadOlder,
                              icon: _viewport.loadingOlder
                                  ? const SizedBox(
                                      width: 12,
                                      height: 12,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 1.5),
                                    )
                                  : const Icon(ZSymbols.history, size: 14),
                              label: Text(
                                tr(context, 'chat.loadOlder'),
                                style: ZType.sub,
                              ),
                            ),
                          );
                        }
                        final groupIndex =
                            index - (state.canLoadOlder ? 1 : 0);
                        final group = groups[groupIndex];
                        final previous =
                            groupIndex > 0 ? groups[groupIndex - 1] : null;
                        final divider = _timeDividerLabel(previous, group);
                        final anchored =
                            anchorPlan.byGroup[groupIndex] ??
                            const <Map<String, dynamic>>[];
                        // Highlight measurement handle (task 11-19 step 4):
                        // one stable GlobalKey per group rowId, mounted on the
                        // group's build root. putIfAbsent keeps the same key
                        // across rebuilds so the element is never re-keyed.
                        final groupRowId = group.first['rowId'];
                        final renderKey = groupRowId is num
                            ? _turnGroupKeys.putIfAbsent(
                                groupRowId.toInt(),
                                () => GlobalKey(
                                  debugLabel:
                                      'turn-group-${groupRowId.toInt()}',
                                ),
                              )
                            : null;
                        // Agent-row memo key (R5/D4): the subagent row can be
                        // appended to another turn's tail (rows.add), leaving
                        // this group's rows identical — a build-time lookup
                        // would never run against the cached group widget.
                        // Shared instance per build pass; only groups holding
                        // an Agent row ask for it.
                        final agentSubagentByRowId = group.any(isAgentTool)
                            ? agentIndex ??= agentSubagentIndex(state.rows)
                            : null;
                        final candidate = ChatTurnGroup(
                          key: ValueKey('turn-${group.first['rowId']}'),
                          rows: group,
                          conversation: widget.host,
                          sessionId: _sessionId ?? '',
                          onAction: _run,
                          state: state,
                          feed: _feed,
                          preview: _preview,
                          confirmWindow: widget.turnFooterConfirmWindow,
                          actions: _actions,
                          editingRowId: _editingRowId,
                          onEditSend: _sendUserEdit,
                          gitController: _git,
                          lastError: _lastError,
                          groupRenderKey: renderKey,
                          agentSubagentByRowId: agentSubagentByRowId,
                          // R5/AC6 closure: restricted row actions
                          // (edit-resend / retry / fork / side-ask)
                          // never render inside a side-chat tab.
                          sideChat: widget.chromeless,
                          // Session availability (task 11-24 R3): resolved
                          // here as construct-time inputs so the group memo
                          // invalidates on a pure availability flip.
                          forkAllowed: state.isActionAllowed('fork'),
                          rewindFilesAllowed:
                              state.isActionAllowed('rewindFiles'),
                        );
                        // Unchanged turn → the identical widget instance;
                        // Flutter skips its whole subtree update.
                        final groupWidget = groupRowId is num
                            ? _groupWidget(groupRowId.toInt(), candidate)
                            : candidate;
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (divider != null) _TimeDivider(label: divider),
                            // Stable identity for the history anchor
                            // compensation: keyed by the turn's first row so
                            // the viewport can re-find the same group after a
                            // prepend remounts the window (the `turn-…` key
                            // prefix is a contract — see transcript_viewport).
                            // The load-older button row stays unkeyed.
                            groupWidget,
                            // D9: interactions anchored to a row of this
                            // group render directly after it (in-stream),
                            // same card component as the bottom strip.
                            for (final interaction in anchored)
                              _interactionCardFor(
                                state: state,
                                conversation: widget.host,
                                interaction: interaction,
                                currentMode: _interactionMode,
                              ),
                          ],
                        );
                      },
                    ),
                  );
                },
              ),
            ),
          );
        },
      ),
    );
  }

  /// The zero-rows view: the plain empty hint, or — when the task view
  /// says the session's turn died server-side (displayStatus "error";
  /// design 09-25 D1/D2) — a start-failed card in the established
  /// phase-pill error vocabulary instead of a misleading "empty" chat.
  /// Gate = error + zero rows + a real (non-draft) session; this branch
  /// only runs after `state.ready`, i.e. an established subscription. A
  /// view miss (null) renders nothing — prefer no card over a wrong
  /// card. A session that gains rows mid-error drops back to the normal
  /// list (the existing task-failure presentation's domain).
  ///
  /// Two card states (task 11-08-error-detail, PRD AC3): with a real
  /// `lastError.message` the body becomes that line (ellipsized) and the
  /// whole card opens the error sheet; without one the generic advice copy
  /// stays and the card is inert — tapping a card that can show no more than
  /// it already does is a dead end.
  Widget _emptyOrStartFailed(BuildContext context, ConversationState state) {
    final sessionId = _sessionId;
    final startFailed = sessionId != null &&
        state.rows.isEmpty &&
        widget.host.taskDisplayStatus(sessionId) == 'error';
    if (!startFailed) {
      return Center(
        child: Text(
          tr(context, 'chat.empty'),
          style: TextStyle(color: ZInk.faint(context)),
        ),
      );
    }
    final lastError = _lastError;
    final errorMessage = errorMessageOf(lastError);
    final card = Container(
      constraints: const BoxConstraints(maxWidth: 320),
      padding: const EdgeInsets.all(ZSpacing.card),
      decoration: BoxDecoration(
        color: ZColors.danger.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(ZRadius.tile),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(ZSymbols.error, size: 20, color: ZInk.dangerTone(context)),
          const SizedBox(height: 8),
          Text(
            tr(context, 'chat.session.startFailedTitle'),
            textAlign: TextAlign.center,
            style: ZType.heading.copyWith(color: ZInk.dangerTone(context)),
          ),
          const SizedBox(height: 4),
          if (errorMessage != null)
            Text(
              errorMessage,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: ZType.sub.copyWith(color: ZInk.soft(context)),
            )
          else
            Text(
              tr(context, 'chat.session.startFailedBody'),
              textAlign: TextAlign.center,
              style: ZType.sub.copyWith(color: ZInk.muted(context)),
            ),
        ],
      ),
    );
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(ZSpacing.card),
        child: errorMessage == null
            ? card
            : InkWell(
                onTap: () =>
                    showErrorDetailSheet(context, error: lastError!),
                borderRadius: BorderRadius.circular(ZRadius.tile),
                child: card,
              ),
      ),
    );
  }

  /// Status strip (queue/interactions). Keyboard-open callers wrap it in a
  /// bottom-aligned positioned slot inside the message Stack, where the
  /// scroll view shrink-wraps to min(intrinsic, stack height) and scrolls
  /// when the banners overflow. The no-keyboard slot caps it the same way
  /// (min(intrinsic, region height minus the list reserve)), so the
  /// self-capping lives in the slot — this builder only stacks the content.
  /// The status pills left it for the transcript's tail ([_statusPills]).
  Widget _statusStrip(BuildContext context, ConversationState state) {
    return SingleChildScrollView(
      // Test handle: the page mounts other SingleChildScrollViews, and only
      // one strip slot is visible per keyboard state.
      key: const ValueKey('chat-status-strip'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _QueueBar(state: state, conversation: widget.host),
          _PendingInteractions(
            state: state,
            conversation: widget.host,
            currentMode: _interactionMode,
          ),
        ],
      ),
    );
  }

  /// Status pills (goal/todo/change/background activity), the transcript's
  /// tail item: list content, so a drag carries them off the bottom edge with
  /// the messages instead of leaving a band over them (2026-12-13 遮挡报告 —
  /// as a strip row they spent list height on a reader away from the newest
  /// end, and floated over the list under the keyboard). The change pill
  /// self-hides on a non-repository workspace and the activity pill follows
  /// the running background tasks. The page's shared preview rides along
  /// (S7/R8b): review-panel file rows dispatch through the same vector as
  /// the chat rows. Under the keyboard the row renders no height: content
  /// that rides the list would otherwise spend the shrunk viewport.
  Widget _statusPills(BuildContext context, ConversationState state) {
    return ChatStatusPills(
      state: state,
      conversation: widget.host,
      feed: _feed,
      git: _git,
      preview: _preview,
      actions: _actions,
      activity: _activityGate,
      runningWorkCounts: () => _runningWorkCounts(
        state,
        subagentsRunningView(state, _feed),
      ),
      // Completed-but-unseen background activities (R4): the pill carries
      // the count until the user opens the management sheet.
      unreadCompletedCount: _unreadCompletedCount(state),
      // Unseen ended failures and stops (activity-ended-rows R1): same "seen
      // on sheet open" rule, per-item through the page's local memory.
      unreadEnded: _endedMemory.unread(state),
      onOpenBackgroundWorks: _showBackgroundWorksSheet,
      // Side chats keep the goal pill visible but inert (design §8).
      sideChat: widget.chromeless,
      suppressed: _KeyboardScope.of(context),
      // Route the panel's entries through the page runner: its catch turns a
      // suspension into the pending notice (task 11-13).
      onPauseGoal: (sid) => _run(
        tr(context, 'chat.goal.pauseFailed'),
        () => widget.host.conversationCommands.pauseGoal(sid),
      ),
      onResumeGoal: (sid) => _run(
        tr(context, 'chat.goal.resumeFailed'),
        () => widget.host.conversationCommands.resumeGoal(sid),
      ),
    );
  }

  /// Laid-out height of the pill tail, read by the pinned landing's content
  /// end ([TranscriptViewport.trailingExtent]) and by the tail-growth follow
  /// in [_onListMetrics]. Zero while it is not built (lazy content off the
  /// end) or takes no height under the keyboard.
  double _pillTailExtent() {
    final box = _pillTailKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return 0;
    return box.size.height;
  }

  /// Bridge degradation flag of the live transport (`session.degraded`,
  /// non-null while the native bridge is down/rebuilding). Null when no
  /// transport is open (`conversationCommands` throws before the first
  /// workspace) — the placeholder then just tracks the slow hint.
  ValueListenable<String?>? _bridgeDegraded() {
    try {
      return widget.host.conversationCommands.degraded;
    } catch (_) {
      return null;
    }
  }

  /// Workspace chip (folder icon + label) shared by the two header forms —
  /// portrait renders it in the second header row, landscape in the compact
  /// app bar (mock 方案 B keeps it visible on both).
  Widget _workspaceChip(BuildContext context) {
    final label = widget.workspaceLabel!;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: ZInk.tile(context),
        borderRadius: BorderRadius.circular(ZRadius.field),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            ZSymbols.folder,
            size: 13,
            color: ZInk.muted(context),
          ),
          const SizedBox(width: 4),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 96),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ZType.sub.copyWith(color: ZInk.muted(context)),
            ),
          ),
        ],
      ),
    );
  }

  /// Portrait second header row: task title + workspace chip + text 更多
  /// (the landscape compact app bar carries the equivalents instead).
  Widget _secondHeaderRow(BuildContext context, String? wsLabel) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 4, 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              widget.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ZType.heading.copyWith(color: ZInk.solid(context)),
            ),
          ),
          if (wsLabel != null) ...[
            const SizedBox(width: 6),
            _workspaceChip(context),
          ],
          PopupMenuButton<String>(
            tooltip: tr(context, 'chat.more'),
            onSelected: _onMoreMenu,
            itemBuilder: _moreMenuItems,
            position: PopupMenuPosition.under,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    tr(context, 'chat.more'),
                    style: ZType.body.copyWith(color: ZInk.accent(context)),
                  ),
                  Icon(
                    ZSymbols.keyboard_arrow_down,
                    size: 16,
                    color: ZInk.accent(context),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Pre-list banner run: subscribe failure / absence tombstone (missing or
  /// deleted session) / off-peak queue card / quota warning — ONE constant
  /// type at ONE constant Column position (spec §8.1; previously these
  /// children were added and removed inline, shifting every later child's
  /// Element pairing on each flip).
  ///
  /// While the keyboard occupies the viewport (R2 10-16) the run is capped
  /// at [_kBannerRunMaxHeight] and scrolls: the IME shrinks the body by its
  /// full inset, and an unbounded run is what could still push the fixed
  /// stack (banners + composer) past the body height — scroll instead of a
  /// RenderFlex overflow. Keyboard down returns the run verbatim, so the
  /// resting layout is unchanged.
  ///
  /// (The GatewayBanner after the list region is NOT part of this run: it
  /// renders after the message list (and, since the 2026-12-06 overflow
  /// fix, after the list region's no-keyboard strip), and moving it here
  /// would reorder the visual stack.)
  Widget _preListBanners(BuildContext context) {
    final run = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // Orphan restore (11-08): a light, neutral banner — the session is
        // coming back, nothing is broken. Sends are absorbed while it shows
        // (see [_send]).
        if (_restoring)
          Material(
            color: ZInk.card(context).withValues(alpha: 0.70),
            child: ListTile(
              dense: true,
              leading: const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 1.5),
              ),
              title: Text(
                tr(context, 'chat.banner.restoring'),
                style: ZType.sub,
              ),
            ),
          ),
        // The classified terminal state of a failed resume: retry goes
        // through the same resume entry (connection-level failures reuse the
        // existing reconnect semantics inside it).
        if (_resumeError != null && !_restoring)
          Material(
            color: ZColors.danger.withValues(alpha: 0.15),
            child: ListTile(
              dense: true,
              title: Text('$_resumeError', style: ZType.sub),
              trailing: TextButton(
                onPressed: _retryResume,
                child: Text(tr(context, 'tasks.retry')),
              ),
            ),
          ),
        if (_error != null && !_sessionMissing)
          Material(
            color: ZColors.danger.withValues(alpha: 0.15),
            child: ListTile(
              dense: true,
              title: Text(
                trP(context, 'chat.subscribe.failed', ['$_error']),
                style: ZType.sub,
              ),
              trailing: TextButton(
                onPressed: _subscribe,
                child: Text(tr(context, 'tasks.retry')),
              ),
            ),
          ),
        // Absence banners: the authoritative subscribe refusal (10-11
        // sessionNotFound terminal) and the cross-terminal deletion
        // tombstone (10-06) — the tombstone's own gateway-animating
        // builder (`chat` in build is captured once per State.build, so
        // only AnimatedBuilders re-run on the session's tombstone
        // notify). Authority precedence: when both hold, the
        //「会话不存在」refusal wins the banner. The always-present slot
        // keeps the Column child list structurally constant (spec
        // §8.1 discipline); the message list above stays read-only
        // either way.
        AnimatedBuilder(
          animation: widget.host,
          builder: (context, _) {
            final missing = _sessionMissing;
            if (!missing && !_tombstoned) return const SizedBox.shrink();
            return Material(
              color: ZColors.danger.withValues(alpha: 0.15),
              child: ListTile(
                dense: true,
                leading: Icon(
                  ZSymbols.delete,
                  color: ZInk.dangerTone(context),
                ),
                title: Text(
                  tr(
                    context,
                    missing
                        ? 'chat.banner.sessionMissing'
                        : 'chat.banner.sessionDeleted',
                  ),
                  style: ZType.sub,
                ),
              ),
            );
          },
        ),
        // D2 off-peak queue card: its own state-driven slot (empty
        // unless the session is bound to an off-peak run with a live
        // queue position).
        _offPeakQueueCard(context),
        if (_showQuotaWarning)
          // Warning-only banner (PRD: the「使用重置券」action moved to
          // the usage sheet; switch model / view usage remain).
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Material(
              key: const ValueKey('quotaWarningBanner'),
              clipBehavior: Clip.antiAlias,
              color: Color.alphaBlend(
                ZColors.danger.withValues(alpha: 0.15),
                ZInk.inset(context),
              ),
              borderRadius: BorderRadius.circular(ZRadius.field),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 2, 12, 2),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            tr(
                              context,
                              _quotaExpired
                                  ? 'chat.quota.expiredTitle'
                                  : 'chat.quota.exhaustedTitle',
                            ),
                            style: ZType.bodyStrong
                                .copyWith(color: ZInk.dangerTone(context)),
                          ),
                        ),
                        // 11-21 R2: page-instance close (the memory lives in
                        // [_dismissedQuotaWarnings]); the compact density keeps
                        // the banner inside [_kBannerRunMaxHeight].
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          tooltip: tr(context, 'common.close'),
                          icon: Icon(
                            ZSymbols.close,
                            size: 18,
                            color: ZInk.muted(context),
                          ),
                          onPressed: _dismissQuotaWarning,
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      tr(
                        context,
                        _quotaExpired
                            ? 'chat.quota.expiredBody'
                            : 'chat.quota.exhaustedBody',
                      ),
                      style: ZType.sub.copyWith(color: ZInk.soft(context)),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding:
                                const EdgeInsets.symmetric(horizontal: 8),
                            // The banner floor is danger 15% over inset: the
                            // text slot reads 4.57:1 there, brandLight only
                            // 3.32:1 (dark returns sky500 unchanged).
                            foregroundColor: ZInk.accentText(context),
                          ),
                          onPressed: _showModelSheet,
                          child: Text(
                            tr(context, 'chat.quota.switchModel'),
                            style: ZType.sub,
                          ),
                        ),
                        if (widget.onOpenUsage != null)
                          TextButton(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              foregroundColor: ZInk.accentText(context),
                            ),
                            onPressed: widget.onOpenUsage,
                            child: Text(
                              tr(context, 'chat.quota.viewUsage'),
                              style: ZType.sub,
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
    return ValueListenableBuilder<bool>(
      valueListenable: _imeOccupied,
      builder: (context, imeOccupied, _) => imeOccupied
          ? ConstrainedBox(
              constraints: const BoxConstraints(
                maxHeight: _kBannerRunMaxHeight,
              ),
              child: SingleChildScrollView(child: run),
            )
          : run,
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;
    // Short viewport (landscape phones, folding half-open; portrait phones
    // are ~844 tall and never trigger): the header collapses to ONE 48px
    // row — back + task title + workspace chip + ⋮ menu — and the second
    // header row (caption + title + text 更多) is dropped entirely, so the
    // message area clears the 40%-of-screen-height density line (mock
    // 方案 B; probe-measured baseline was 37.4%).
    final short = MediaQuery.heightOf(context) < 480;
    final wsLabel = (widget.workspaceLabel ?? '').isEmpty
        ? null
        : widget.workspaceLabel;
    // This build deliberately does NOT read the IME inset: the keyboard
    // animation delivers a fresh inset every frame (~300ms), and a dependency
    // here rebuilt the whole page per frame — app bar, row regrouping,
    // markdown relayout (2026-09-20 真机掉帧). The dependency lives in
    // _KeyboardProbe instead (placed ABOVE the Scaffold: the body's
    // MediaQuery strips the bottom inset, so nothing inside the body could
    // read it anyway) and only the strip slots consume it. The Scaffold
    // itself still depends on the inset and re-lays-out every frame — that
    // part is unavoidable — but as long as this build stays idle the body
    // widget instance it receives is identical, Element updates short-circuit
    // on widget identity and the entire chat content subtree skips rebuild;
    // only the cheap layout shrink remains (an order of magnitude cheaper).
    final chat = Scaffold(
      // Chromeless tab (M0-b spike A): the host page already carries the
      // app bar, so a nested one would stack two title bars.
      appBar: widget.chromeless ? null : _appBar(context, short, wsLabel),
      body: SafeArea(
        top: false,
        bottom: false,
        child: _tabContainer(context, state, short: short, wsLabel: wsLabel),
      ),
    );
    return _KeyboardProbe(
      imeOccupied: _imeOccupied,
      child: AnimatedBuilder(
        animation: widget.host,
        builder: (context, _) =>
            widget.host.kicked ||
                    _takeoverInFlight ||
                    (_takeoverFailed &&
                        widget.host.status != DeviceStatus.connected)
            ? Stack(children: [chat, _kickedOverlay(context)])
            : chat,
      ),
    );
  }

  /// The page app bar. Extracted unchanged so the chromeless tab can drop
  /// it with one null (step B1); the theme cycle and 更多 menu leave with
  /// it — a known side-chat limitation (design D2).
  AppBar _appBar(BuildContext context, bool short, String? wsLabel) {
    return AppBar(
      automaticallyImplyLeading: !widget.embedded,
      toolbarHeight: short ? 48 : null,
      title: short
          ? Row(
              children: [
                Expanded(
                  child: Text(
                    widget.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ZType.heading.copyWith(
                      color: ZInk.solid(context),
                    ),
                  ),
                ),
                if (wsLabel != null) ...[
                  const SizedBox(width: 6),
                  _workspaceChip(context),
                ],
              ],
            )
          : Text(tr(context, 'chat.appBar')),
      actions: [
        if (widget.theme != null)
          IconButton(
            icon: Icon(switch (widget.theme!.mode) {
              ThemeMode.dark => ZSymbols.dark_mode,
              ThemeMode.light => ZSymbols.light_mode,
              _ => ZSymbols.brightness_6,
            }, size: 20),
            tooltip: tr(context, 'settings.theme'),
            onPressed: widget.theme!.cycle,
          ),
        // Landscape compact: the second row's text 更多 becomes the ⋮
        // icon here (same menu).
        if (short)
          PopupMenuButton<String>(
            icon: const Icon(ZSymbols.more_vert, size: 22),
            tooltip: tr(context, 'chat.more'),
            onSelected: _onMoreMenu,
            itemBuilder: _moreMenuItems,
            position: PopupMenuPosition.under,
          ),
      ],
    );
  }

  /// Tab container of the host chat page (design 11-11-btw-side-chat §4,
  /// steps B1/B2). The main conversation keeps the chrome; its body shares
  /// one keyed stack with the side-chat pages, so each tab keeps its own
  /// State (scroll position, composer draft — AC4).
  ///
  /// Not an [IndexedStack]: the SDK wraps every child in an UNKEYED
  /// `_VisibilityScope`, so removing a middle tab re-pairs the later children
  /// positionally and rebuilds their State (widget-level probe, 2026-11-12 —
  /// the "关中间 tab 不串 State" AC fails with IndexedStack). The offstage
  /// stack below keeps the same visible-side semantics (only the selected
  /// child is painted, hit-tested, honoured for semantics and visited by
  /// default finders) while the keys sit at the child boundary.
  ///
  /// Layout (mock decision 1): the task title row is parent identity, so it
  /// is hoisted above the strip and out of the per-tab bodies — it stays
  /// still across switches. The strip sits below it and above the message
  /// area. With no side tabs the whole container degrades to the plain main
  /// body (the pre-B2 tree).
  Widget _tabContainer(
    BuildContext context,
    ConversationState? state, {
    required bool short,
    required String? wsLabel,
  }) {
    final parentId = _sessionId;
    final tabs = _sideTabs;
    if (parentId == null || tabs.isEmpty) {
      // A chromeless page is always a child of a host container that draws
      // the shared title row above the strip, so it never draws its own
      // (mock decision 1: the row is parent identity, not tab identity).
      return _mainTabBody(
        context,
        state,
        short: short,
        wsLabel: wsLabel,
        showHeaderRow: !widget.chromeless,
      );
    }
    final mainBody = _mainTabBody(
      context,
      state,
      short: short,
      wsLabel: wsLabel,
      showHeaderRow: false,
    );
    // A tab may vanish under the controller (close / destroy / self-heal);
    // the main tab takes over until the user switches again.
    final requested = _tabs.activeId;
    final activeId =
        requested != null && tabs.any((tab) => tab.sessionId == requested)
            ? requested
            : parentId;
    final showSide = activeId != parentId;
    final stack = Stack(
      children: [
        _tabSlot(sessionId: parentId, active: !showSide, child: mainBody),
        for (final tab in tabs)
          _tabSlot(
            sessionId: tab.sessionId,
            active: tab.sessionId == activeId,
            child: ChatPage(
              host: widget.host,
              sessionId: tab.sessionId,
              title: trP(context, 'sideChat.tab.title', ['${tab.ordinal}']),
              theme: widget.theme,
              chromeless: true,
              isActive: tab.sessionId == activeId,
              // The host's resolved controller (test-injected or owned):
              // a nested side page must switch through the same seam.
              tabsController: _tabs,
              onSideChatUnavailable: () =>
                  unawaited(_selfHealSideTab(tab.sessionId)),
            ),
          ),
      ],
    );
    return Column(
      children: [
        _headerRowSlot(context, short: short, wsLabel: wsLabel),
        SideChatTabBar(
          parentSessionId: parentId,
          tabs: tabs,
          activeId: activeId,
          onSelect: _switchTab,
          onClose: _closeSideChatTab,
          onDestroy: _destroySideChatTab,
        ),
        Expanded(
          // Back on a side tab returns to the main tab instead of leaving
          // the page (AC11); on the main tab the route pop proceeds as
          // before. An embedded pane owns no route of its own (the
          // surrounding page does), so it keeps its pre-B2 pop semantics —
          // the gate only guards a page that is its own route. Precedent:
          // off_peak_page.dart's discard gate.
          child: widget.embedded
              ? stack
              : PopScope(
                  canPop: !showSide,
                  onPopInvokedWithResult: (didPop, _) {
                    if (didPop) return;
                    _switchTab(parentId);
                  },
                  child: stack,
                ),
        ),
      ],
    );
  }

  /// One keyed tab slot. [Offstage] lays the hidden child out but paints,
  /// hit-tests and publishes nothing for it — the same visible-side contract
  /// [IndexedStack] gives, minus its unkeyed wrapping.
  Widget _tabSlot({
    required String sessionId,
    required bool active,
    required Widget child,
  }) {
    return Positioned.fill(
      key: ValueKey('chat-tab-$sessionId'),
      child: Offstage(
        offstage: !active,
        child: TickerMode(
          // IndexedStack provides no TickerMode (M0-b A2): a hidden tab's
          // spinners would otherwise keep animating for nothing.
          enabled: active,
          // Offstage does NOT exclude focus (IndexedStack does); a hidden
          // composer must not take the IME (M0-b G1, AC11).
          child: ExcludeFocus(excluding: !active, child: child),
        ),
      ),
    );
  }

  /// Switches the visible tab (the parent session id selects the main tab).
  /// The losing tab's composer drops focus once its slot turns offstage
  /// (ExcludeFocus — M0-b G1); the explicit unfocus covers the case where the
  /// IME is already up and would otherwise stay attached to the old field.
  void _switchTab(String sessionId) {
    FocusScope.of(context).unfocus();
    _tabs.activate(sessionId);
  }

  /// Rebuilds when the tab switch seam moves (the host page only: chromeless
  /// children receive `isActive` through their own rebuild).
  void _onTabsControllerChanged() {
    if (!mounted) return;
    // Switching to a side-chat tab hides the main conversation: its
    // suspension chip and pending quote chips are dropped with the tab
    // (task 11-13 lifecycle).
    if (_tabs.activeId != _sessionId) {
      if (_suspendedSendId != null) _clearSuspendedSend();
      _quotes.clear();
    }
    setState(() {});
  }

  /// Mirrors the host's tab list into [_sideTabs] on relevant notifies,
  /// rebuilding only when it actually changed (the directory tail notifies
  /// frequently and a spurious setState would relayout the whole chat).
  void _syncSideTabs() {
    final parentId = _sessionId;
    if (parentId == null || widget.chromeless || !mounted) return;
    final next = widget.host.sideChatTabs(parentId);
    if (_sameTabs(next, _sideTabs)) return;
    setState(() => _sideTabs = next);
  }

  static bool _sameTabs(List<SideChatTab> a, List<SideChatTab> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].sessionId != b[i].sessionId || a[i].ordinal != b[i].ordinal) {
        return false;
      }
    }
    return true;
  }

  /// Restore entry (R8/AC9): the state layer reads the persisted manifest,
  /// validates it against `listSessions` and replays it. The page awaits the
  /// contract, then re-reads [ChatPageHost.sideChatTabs] — a restored tab
  /// whose subscription then fails self-heals through [_selfHealSideTab]
  /// (design §3).
  Future<void> _restoreSideChats() async {
    final parentId = _sessionId;
    if (parentId == null || widget.chromeless) return;
    try {
      await widget.host.restoreSideChatTabs(parentId);
    } catch (e) {
      debugPrint('[chat] restore side chats $parentId failed: $e');
      return;
    }
    if (!mounted) return;
    _syncSideTabs();
  }

  /// Removes a side-chat tab whose session is gone (AC9's self-heal). Only
  /// an authoritative refusal reaches here, so the state layer's destroy
  /// path (soft delete + manifest prune, idempotent for a session that
  /// already vanished) is the right teardown; a failed destroy keeps the tab
  /// so the user can retry.
  Future<void> _selfHealSideTab(String sessionId) async {
    final parentId = _sessionId;
    if (parentId == null) return;
    try {
      await widget.host.destroySideChatTab(parentId, sessionId);
    } catch (e) {
      debugPrint('[chat] side chat $sessionId self-heal failed: $e');
      return;
    }
    if (!mounted) return;
    _tabs.activate(parentId);
    _syncSideTabs();
  }

  /// Closes a side-chat tab (R4/AC5). Step B2 wires the seam and the
  /// discoverability toast (design §6: close is restorable, so the user must
  /// hear about the way back); the device smoke test belongs to step D1. The
  /// state layer answers with the full teardown (closeSession + unsubscribe
  /// + registry removal) and never throws — its fault matrix degrades to the
  /// local teardown. Switching to the main tab first keeps the strip from
  /// painting a tab that is about to leave.
  Future<void> _closeSideChatTab(SideChatTab tab) async {
    final parentId = _sessionId;
    if (parentId == null) return;
    if (_tabs.activeId == tab.sessionId) _switchTab(parentId);
    try {
      await widget.host.closeSideChatTab(parentId, tab.sessionId);
    } catch (e) {
      // Contract says close never throws; a surprise still must not wedge
      // the strip (the next host notify re-syncs either way).
      debugPrint('[chat] close side chat ${tab.sessionId} failed: $e');
    }
    if (!mounted) return;
    _syncSideTabs();
    _toast(trP(context, 'sideChat.closed', ['${tab.ordinal}']));
  }

  /// Destroys a side-chat tab (R9/AC10). The irreversible-action confirmation
  /// (design §7) gates this call: cancel — the text button, the barrier or the
  /// back key — leaves the tab and the active tab untouched. Only an explicit
  /// confirm switches to the main tab and runs the port. A non-idempotent
  /// delete fault keeps the tab (the state layer rethrows) and surfaces the
  /// failure — a silent no-op would read as a broken menu item.
  Future<void> _destroySideChatTab(SideChatTab tab) async {
    final parentId = _sessionId;
    if (parentId == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogCtx) => AlertDialog(
        title:
            Text(trP(dialogCtx, 'sideChat.destroy.title', ['${tab.ordinal}'])),
        content: Text(tr(dialogCtx, 'sideChat.destroy.desc')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, false),
            child: Text(tr(dialogCtx, 'common.cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogCtx).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(dialogCtx, true),
            child: Text(tr(dialogCtx, 'sideChat.menu.destroy')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    if (_tabs.activeId == tab.sessionId) _switchTab(parentId);
    try {
      await widget.host.destroySideChatTab(parentId, tab.sessionId);
    } catch (e) {
      debugPrint('[chat] destroy side chat ${tab.sessionId} failed: $e');
      if (!mounted) return;
      _toast(trP(context, 'tasks.opFailed', ['$e']));
      return;
    }
    if (!mounted) return;
    _syncSideTabs();
    _toast(trP(context, 'sideChat.destroyed', ['${tab.ordinal}']));
  }

  /// The task title row, lifted out of [_mainTabBody] so the tab container
  /// can keep it above the strip (mock decision 1: parent identity stays put
  /// across switches). The slot itself stays occupied — constant type,
  /// constant Column position (spec §8.1: a toggling child here shifts every
  /// later child's pairing). Two folds render the same placeholder inside
  /// it: `short` (landscape) and the IME-occupied viewport (R2 10-16 — the
  /// keyboard shrinks the body to short-viewport territory while heightOf
  /// stays at the full screen, so plain `short` never fires). The inset is
  /// not read here; the probe owns the hysteresis flip (§8.2).
  Widget _headerRowSlot(
    BuildContext context, {
    required bool short,
    required String? wsLabel,
  }) {
    return ValueListenableBuilder<bool>(
      valueListenable: _imeOccupied,
      builder: (context, imeOccupied, _) => _contentCol(
        short || imeOccupied
            ? const SizedBox.shrink()
            : _secondHeaderRow(context, wsLabel),
      ),
    );
  }

  /// The main conversation body segments, lifted out of the Scaffold body
  /// so the tab container can place them beside the side-chat pages (step
  /// B1). The page Column keeps the pre-B1 child order minus the
  /// no-keyboard strip slot, which moved into the list region (2026-12-06
  /// overflow fix: it is now the second child of the list region's Column,
  /// which also hosts the message list's Expanded, so the region's height
  /// bounds it). The IME/status-strip invariants (constant type, constant
  /// Column position) still hold on both Columns.
  ///
  /// [showHeaderRow] is false only inside the tab container, which hoists
  /// the task title row above the strip (mock decision 1: the row is parent
  /// identity and must stay put while tabs switch). The slot stays occupied
  /// by an empty box so the Column keeps its child count and every later
  /// child keeps its index (spec §8.1) — the header row's presence never
  /// re-pairs the composer.
  Widget _mainTabBody(
    BuildContext context,
    ConversationState? state, {
    required bool short,
    required String? wsLabel,
    bool showHeaderRow = true,
  }) {
    // Built once and handed to the list region's LayoutBuilder below: that
    // builder re-runs on every layout constraint frame of the IME
    // animation, and rebuilding the Stack there would rebuild the whole
    // chat subtree per frame (spec §8.2).
    final messageStack = Stack(
      children: [
        Positioned.fill(child: _messageList(context, state)),
        // Jump-to-newest control: floating in the message area it
        // covers the list only — the takeover cover, sheets and menus
        // are page-level layers painted above it.
        Positioned.fill(
          bottom: 8,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: JumpToBottomButton(
              visible: !_stickToBottom,
              onPressed: _animateToBottom,
            ),
          ),
        ),
        // Turn navigator (task 10-14): right-edge query strip,
        // vertically centered, the visual bars falling entirely
        // inside the list's existing 16dp right padding — content
        // never yields, zero overlap by construction. The 44dp
        // hit band's inner 28dp lies over content by design
        // (taps jump; drags pass through to the list). The mount
        // is a full fill so the long-press overlay (R2, design
        // §3.1) can span its 68dp float panel plus the
        // outside-tap barrier; every inactive pixel inside the
        // component stays transparent to hit tests.
        Positioned.fill(
          child: state == null || _queryRowIds.length < 2
              ? const SizedBox.shrink()
              : AnimatedBuilder(
                  animation: state,
                  builder: (context, _) =>
                      ValueListenableBuilder<int?>(
                        valueListenable: _activeQueryIndex,
                        builder: (context, active, _) =>
                            TurnNavigator(
                              key: _turnNavigatorKey,
                              rowIds: _queryRowIds,
                              activeIndex: active,
                              canLoadOlder: state.canLoadOlder,
                              onJump: _jumpToQuery,
                            ),
                      ),
                ),
        ),
        // Status strip while the IME is up: floats over the list
        // bottom instead of being a Column flex child. The loose
        // Flexible it used before (09-18 R2) split the remaining
        // height with the Expanded list 1:1 and RenderFlex never
        // redistributes what a loose child leaves unused — the free
        // space pooled at the Column tail, leaving a blank band the
        // height of the strip's unused share between the composer
        // and the keyboard (2026-09-20 真机报告). Anchored to the
        // bottom it shrink-wraps to min(intrinsic, stack height),
        // so the strip still scrolls when the banners overflow and
        // the composer stays pinned above the IME.
        // The Positioned.fill is unconditional — the slot inside
        // consults _KeyboardScope; a conditional here would flip the
        // Stack's child count on every keyboard toggle.
        Positioned.fill(
          child: _StatusStripSlot(
            floating: true,
            state: state,
            buildStrip: _statusStrip,
          ),
        ),
      ],
    );
    final body = Column(
      children: [
        if (showHeaderRow)
          _headerRowSlot(context, short: short, wsLabel: wsLabel)
        else
          const SizedBox.shrink(),
        _preListBanners(context),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              // The list region's own height is the only bound the strip
              // may use: the page Column's remaining space is what the
              // composer stack leaves after its intrinsic children, and the
              // body MediaQuery still reports the full screen height.
              final regionHeight = constraints.maxHeight;
              final reserve = math.min(
                _kStatusStripListReserve,
                regionHeight / 2,
              );
              final stripCap = math.max(0.0, regionHeight - reserve);
              return Column(
                children: [
                  Expanded(child: messageStack),
                  // Status strip (goal/works/queue/interactions), the
                  // no-keyboard variant: an unconditional child of this
                  // region Column, capped at [stripCap] so the strip
                  // scrolls inside itself instead of pushing the composer
                  // off screen (2026-12-06: two stacked permission cards
                  // overflowed the page Column by 93dp on the device).
                  // Plain intrinsic height while it fits — never Flexible,
                  // which would split leftover space with the list and
                  // shrink the strip below its intrinsic height on short
                  // viewports (internal-task R2). While the IME is up the
                  // strip renders inside the Stack above and this slot
                  // returns an empty box; the page Column that holds the
                  // composer has no child that toggles with the keyboard,
                  // so its Element never shifts — a disappearing strip
                  // child shifted every later child, remounted the
                  // composer on the first IME inset frame and cancelled
                  // the just-shown keyboard (2026-09-20 真机
                  // IME_ANIMATION_CANCEL 回归).
                  _StatusStripSlot(
                    floating: false,
                    maxHeight: stripCap,
                    state: state,
                    buildStrip: _statusStrip,
                  ),
                ],
              );
            },
          ),
        ),
        AnimatedBuilder(
          animation: widget.host,
          builder: (context, _) =>
              _GatewayBanner(sessionLink: widget.host),
        ),
        if (_showSlash)
          _SlashCommandBar(
            query: _inputController.text,
            items: _slashItems,
            onSelect: (item) {
              if (item.name == 'compact') {
                _inputController.text = '/compact';
                _send();
              } else {
                _inputController.text = item.insert;
                _inputController.selection = TextSelection.collapsed(
                  offset: _inputController.text.length,
                );
                setState(() => _showSlash = false);
              }
            },
          ),
        if (_progress != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Row(
              children: [
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 1.5),
                ),
                const SizedBox(width: 8),
                Text(
                  _progress!,
                  style: ZType.caption.copyWith(color: ZInk.muted(context)),
                ),
              ],
            ),
          ),
        if (_pendingFiles.isNotEmpty)
          _PendingFilesBar(
            files: _pendingFiles,
            uploadProgress: _uploadProgress,
            onRemove: (i) {
              final removed = _pendingFiles[i];
              final uploadId = removed.uploadId;
              setState(() => _pendingFiles.removeAt(i));
              // Design 3.2 trigger 2: a removed file whose upload is still in
              // flight aborts it (fire-and-forget; failures are logged only).
              final sessionId = _sessionId;
              if (uploadId != null && sessionId != null) {
                unawaited(
                  widget.host.conversationCommands.attachmentAbort(
                    sessionId,
                    uploadId,
                  ),
                );
              }
              unawaited(
                widget.host.chatDraftStore.removeAttachmentAt(
                  _draftKey,
                  i,
                ),
              );
            },
          ),
        // Locally-queued replayable messages (3.12.3): sits directly
        // above the composer like the pendingCommands cards.
        // Null queue (pre-3.12.3 desktop / not connected) renders nothing.
        AnimatedBuilder(
          animation: widget.host,
          builder: (context, _) {
            final replayable = widget.host.replayableQueue;
            if (replayable == null) return const SizedBox.shrink();
            return AnimatedBuilder(
              animation: replayable,
              builder: (context, _) => _ReplayableQueueBar(queue: replayable),
            );
          },
        ),
        // Pending selection quotes of the next send (task 11-13 R1).
        if (_quotes.isNotEmpty)
          QuoteChipBar(
            quotes: _quotes,
            onRemove: (i) => setState(() => _quotes.removeAt(i)),
          ),
        // Desktop runtime initialization state (task 11-24 R2/R3):
        // 「初始化任务中」 while the historyFirst runtime recovers behind the
        // rendered history, and a failure banner with a retry that passes the
        // failed `attemptId` back verbatim. Unconditional slot at a constant
        // position (spec §8.1): it shrink-wraps internally when the runtime
        // is ready, so the composer's Element pairing never shifts.
        _RuntimeInitBannerSlot(
          state: state,
          retrying: _recoveringRuntime,
          onRetry: _retryRuntimeInit,
        ),
        AnimatedBuilder(
          animation: (state == null)
            ? widget.host
            : Listenable.merge([state, widget.host]),
          builder: (context, _) {
            return _contentCol(
              _InputBar(
                controller: _inputController,
                sending: _sending,
                hasAttachments: _pendingFiles.isNotEmpty,
                hasQuotes: _quotes.isNotEmpty,
                isDraft: _sessionId == null,
                state: state,
                prep: _prep,
                draftConfig: _draftConfig,
                conversation: widget.host,
                sessionTruth: widget.host,
                sessionId: _sessionId,
                suspendedCommandId: _suspendedSendId,
                onSend: _send,
                onAddMenu: _openAddContextMenu,
                onModelSheet: _showModelSheet,
                onUsage: _showUsageSheet,
                onWorkspaceHookReview: _workspaceHookEntryVisible(state)
                    ? _showWorkspaceHookSheet
                    : null,
              ),
              maxWidth: _kComposerColumnWidth,
            );
          },
        ),
      ],
    );
    // The slash popup caps itself against the body's LAID-OUT height (the
    // body MediaQuery keeps the full-screen height, so an IME-shrunk body
    // is only visible here). [body] is built once and handed back unchanged
    // on every constraint pass, so the IME animation's per-frame layout
    // changes stop at this builder — the popup, a scope dependent, is the
    // only child that re-caps. The list region's own LayoutBuilder
    // (_kStatusStripListReserve) only applies the strip cap: each pass
    // rebuilds the list region's Column, its Expanded and the strip slot
    // itself; the message Stack is built once outside it.
    return LayoutBuilder(
      builder: (context, constraints) => _SlashPopupHeightScope(
        available: constraints.maxHeight,
        child: body,
      ),
    );
  }

  Widget _kickedOverlay(BuildContext context) {
    return Positioned.fill(
      child: Material(
        // Ambient page surface: follows both theme modes and the OLED
        // pure-black collapse instead of re-listing the dark ladder.
        color: Theme.of(context)
            .scaffoldBackgroundColor
            .withValues(alpha: 0.92),
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(ZSpacing.emptyState),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  ZSymbols.phonelink_erase,
                  size: 44,
                  color: ZInk.dangerTone(context),
                ),
                const SizedBox(height: 16),
                Text(
                  tr(context, 'chat.kicked.title'),
                  style: ZType.heading,
                ),
                const SizedBox(height: 8),
                Text(
                  tr(context, 'chat.kicked.body'),
                  textAlign: TextAlign.center,
                  style: ZType.body.copyWith(color: ZInk.faint(context)),
                ),
                if (_takeoverFailed) ...[
                  const SizedBox(height: 8),
                  Text(
                    tr(context, 'chat.op.failed.generic'),
                    textAlign: TextAlign.center,
                    style: ZType.sub.copyWith(color: ZInk.dangerTone(context)),
                  ),
                ],
                const SizedBox(height: 20),
                FilledButton.icon(
                  // R2: the overlay stays up until the takeover settles; the
                  // button reports the wait and swallows a second tap.
                  onPressed: _takeoverInFlight ? null : _takeOverFromKicked,
                  icon: const Icon(ZSymbols.refresh, size: 18),
                  label: Text(
                    tr(
                      context,
                      _takeoverInFlight
                          ? 'status.connecting'
                          : 'chat.kicked.reconnect',
                    ),
                  ),
                ),
                if (_takeoverInFlight) ...[
                  const SizedBox(height: 16),
                  const LinearProgressIndicator(minHeight: 2),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Manual takeover from the kicked overlay (R2/R3): `reconnect()` runs the
  /// full suspend + connect, and success is judged only after it settles
  /// (`connected` and still not kicked) — not by the transient `kicked` flag.
  Future<void> _takeOverFromKicked() async {
    if (_takeoverInFlight) return;
    setState(() {
      _takeoverInFlight = true;
      _takeoverFailed = false;
    });
    await _run(tr(context, 'chat.op.failed.generic'), widget.host.reconnect);
    if (!mounted) return;
    final ok = widget.host.status == DeviceStatus.connected &&
        !widget.host.kicked;
    setState(() {
      _takeoverInFlight = false;
      _takeoverFailed = !ok;
    });
    if (ok) _toast(tr(context, 'status.tookOver'));
  }

  PopupMenuItem<String> _menuItem(
    String value,
    IconData icon,
    String key, {
    bool enabled = true,
  }) {
    return PopupMenuItem(
      value: value,
      enabled: enabled,
      child: Row(
        children: [
          Icon(icon, size: 18),
          const SizedBox(width: 8),
          Text(tr(context, key)),
        ],
      ),
    );
  }

  /// Centered HH:mm divider between two groups whose timestamps are more
  /// than 10 minutes apart (timeline separators). Rows without a
  /// recognizable timestamp field produce no divider.
  String? _timeDividerLabel(
    List<Map<String, dynamic>>? previous,
    List<Map<String, dynamic>> group,
  ) {
    final prevAt = rowTimestamp(previous?.first);
    final at = rowTimestamp(group.first);
    if (at == null) return null;
    if (prevAt != null && at - prevAt < 10 * 60 * 1000) return null;
    final time = DateTime.fromMillisecondsSinceEpoch(at).toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(time.hour)}:${two(time.minute)}';
  }

  /// Fork flow shared by the message-action sheet and the feedback row
  /// (task C1, official parity): send `forkAssistant`, then — like the web's
  /// onFork — push the ack's new sessionId as a fresh ChatPage (the landing
  /// IS the feedback; no extra toast), or snack the fallback copy when the
  /// server acked created without a usable id (the row surfaces via
  /// sessions-index). Failures keep [_run]'s snack shapes: a non-pass status
  /// reads 「分叉失败: `reasonCode|status`」, a thrown error goes through
  /// commandErrorCopy/businessErrorCopy (busy and resolve-failure map to
  /// plain-language copy).
  ///
  /// Lives on the page since ADR-0008 rule ii: the pushed page reuses this
  /// page's host, workspace chip and theme; the timeline holds only the
  /// [ChatPageActions] callback.
  Future<void> _forkToNewSession(
    BuildContext context,
    String sessionId,
    Map<String, dynamic> target,
  ) async {
    // R5/AC6 closure: forkAssistant is restricted in a side chat. The row
    // entries are hidden by the timeline's `sideChat` gate; this keeps the
    // command unreachable even if a callback leaks through.
    if (widget.chromeless) return;
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final locale = localeOf(context);
    final errorPrefix = tr(context, 'chat.action.fork.failed');
    final createdCopy = tr(context, 'chat.fork.created');
    final suspendedCopy = tr(context, 'chat.suspend.pending');
    final draftTitle = tr(context, 'tasks.new');
    dynamic ack;
    try {
      ack = await widget.host.conversationCommands
          .forkAssistant(sessionId, target);
    } catch (e) {
      debugPrint('[chat] $errorPrefix: $e');
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            e is CommandSuspendedException
                ? suspendedCopy
                : commandErrorCopy('$e', locale) ??
                      businessErrorCopy('$e', locale) ??
                      '$errorPrefix: $e',
          ),
        ),
      );
      return;
    }
    final newId = forkSessionIdOf(ack);
    if (newId != null) {
      navigator.push(
        zRoute(
          (_) => ChatPage(
            host: widget.host,
            sessionId: newId,
            title: draftTitle,
            workspaceLabel: widget.workspaceLabel,
            theme: widget.theme,
          ),
        ),
      );
      return;
    }
    // Same pass-set as the wire (accepted | duplicate carry the result) —
    // unlike _run's generic check, `duplicate` here means "created" (the
    // commandId dedupe replaying the original ack).
    final status = ack is Map ? ack['status'] : null;
    if (status == 'accepted' || status == 'duplicate') {
      messenger.showSnackBar(SnackBar(content: Text(createdCopy)));
    } else if (status != null) {
      messenger.showSnackBar(
        SnackBar(content: Text('$errorPrefix: ${ack['reasonCode'] ?? status}')),
      );
    }
  }

  /// Side-chat flow behind the message-action sheet's 「在辅助对话中提问」
  /// entry (task parity-reference D2, official ask-in-side-chat parity): ask
  /// the user what to send, then create the side chat through the SAME tab
  /// flow as the `/side` `/btw` aliases (R6, design §5) — the new tab appears
  /// and activates in place, with no full-screen route pushed over the main
  /// conversation. Cancelled or blank input creates NOTHING: ZGo never sends
  /// a first message the user did not type.
  ///
  /// Lives on the page since ADR-0008 rule ii (same host reuse rule as
  /// [_forkToNewSession]).
  Future<void> _startSelectionSideChat(
    BuildContext context,
    String sessionId,
  ) async {
    // R5/AC6 closure: a side chat cannot create another side chat. The
    // row-sheet entry is hidden by the timeline's `sideChat` gate; this is
    // the page-side guard for any other path.
    if (widget.chromeless) return;
    // The callback carries the row's session id — always this page's own
    // (the timeline is built here); a mismatch would mean the action came
    // from another conversation, whose tabs this page does not own.
    if (sessionId != _sessionId) return;
    // One creation at a time (the same busy window as the composer's alias
    // submit, R2/design §5): a second entry while the create RPC is in
    // flight is swallowed.
    if (_creatingSideChat) return;
    final dialogTitle = tr(context, 'chat.selections.askInSideChat');
    final hint = tr(context, 'chat.selections.askHint');
    final cancelCopy = tr(context, 'devices.add.cancel');
    final confirmCopy = tr(context, 'chat.selections.askConfirm');
    final asked = await showDialog<String>(
      context: context,
      useRootNavigator: false,
      builder: (_) => _AskSideChatDialog(
        title: dialogTitle,
        hint: hint,
        cancelCopy: cancelCopy,
        confirmCopy: confirmCopy,
      ),
    );
    final text = asked?.trim() ?? '';
    // Empty/cancel: create nothing, send no first message.
    if (text.isEmpty) return;
    if (!mounted) return;
    setState(() => _creatingSideChat = true);
    try {
      // The dialog's text is the first message; the composer is unrelated
      // here (it may hold the user's own draft), so it must not be cleared.
      await _createSideChat(firstInput: text, clearComposer: false);
    } finally {
      if (mounted) setState(() => _creatingSideChat = false);
    }
  }
}

/// ------------------------------------------------------- keyboard scope

/// IME "occupies the viewport" hysteresis band (dp, R2 10-16): the fold
/// engages once the bottom inset is past [_kImeOccupiedEnter] and releases
/// only below [_kImeOccupiedExit]. The band in between keeps the fold stable
/// while the ~300ms IME animation runs and while OEM candidate strips make
/// the inset jitter.
const double _kImeOccupiedEnter = 100;
const double _kImeOccupiedExit = 80;

/// Publishes the keyboard-open state to the strip slots via [_KeyboardScope]
/// and the keyboard-occupied-viewport boolean to the fold slots via
/// [imeOccupied]. Deliberately the only widget in the page that depends on
/// the IME inset (besides the Scaffold's own layout): the animation delivers
/// a fresh inset every frame for ~300ms, and a dependency in ChatPage.build
/// would rebuild the whole page per frame (2026-09-20 真机掉帧). This probe
/// rebuilds instead and returns the identical child widget, so Element
/// updates short-circuit below it; the scope notifies its dependents only
/// when the boolean flips, and [imeOccupied] only at the hysteresis band
/// edges — its listeners rebuild their own small slot, never the page.
class _KeyboardProbe extends StatefulWidget {
  const _KeyboardProbe({required this.imeOccupied, required this.child});

  /// Owned by [_ChatPageState]; flipped in place (see [imeOccupied]).
  final ValueNotifier<bool> imeOccupied;

  final Widget child;

  @override
  State<_KeyboardProbe> createState() => _KeyboardProbeState();
}

class _KeyboardProbeState extends State<_KeyboardProbe> {
  bool _open = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Read here, above the Scaffold: the Scaffold strips the bottom view
    // inset from the body's MediaQuery (removeViewInsets), so widgets inside
    // the body can never see the real value (that is why the old read lived
    // in ChatPage.build).
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    _open = bottom > 0;
    // Hysteresis flip (R2 10-16): a ValueNotifier setter no-ops on an equal
    // value, so only the two band edges ever notify — the fold slots
    // rebuild on the enter/exit frame, not on every animated inset frame.
    widget.imeOccupied.value = widget.imeOccupied.value
        ? bottom > _kImeOccupiedExit
        : bottom > _kImeOccupiedEnter;
  }

  @override
  Widget build(BuildContext context) {
    return _KeyboardScope(open: _open, child: widget.child);
  }
}

class _KeyboardScope extends InheritedWidget {
  const _KeyboardScope({required this.open, required super.child});

  final bool open;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_KeyboardScope>()?.open ??
      false;

  @override
  bool updateShouldNotify(_KeyboardScope oldWidget) => oldWidget.open != open;
}

/// Status-strip slot — the keyboard-aware leaf of the chat page. One class
/// for both call sites in [_mainTabBody]: the floating variant anchors the
/// open-keyboard strip to the message Stack's bottom (the Stack already
/// bounds it), the closed-keyboard variant is an unconditional child of the
/// list region's Column and caps at [maxHeight] so the strip scrolls inside
/// itself instead of pushing the composer off screen; the placeholder
/// discipline that keeps the composer mounted is documented at the call
/// site.
class _StatusStripSlot extends StatelessWidget {
  const _StatusStripSlot({
    required this.floating,
    required this.state,
    required this.buildStrip,
    this.maxHeight,
  });

  final bool floating;
  final ConversationState? state;
  final Widget Function(BuildContext context, ConversationState state)
      buildStrip;

  /// Upper bound for the closed-keyboard variant, in the list region's
  /// coordinates. Null (or infinite) means unconstrained; the floating
  /// variant never uses it.
  final double? maxHeight;

  @override
  Widget build(BuildContext context) {
    final keyboardOpen = _KeyboardScope.of(context);
    final state = this.state;
    if (state == null) return const SizedBox.shrink();
    // The state dependency is kept inside the leaf, separate from the inset
    // one: an inset frame rebuilds only this slot, a state change only
    // refreshes the strip content.
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        final visible = floating ? keyboardOpen : !keyboardOpen;
        if (!visible) return const SizedBox.shrink();
        final strip = buildStrip(context, state);
        if (floating) {
          return Align(alignment: Alignment.bottomCenter, child: strip);
        }
        // A bounded max height makes the SingleChildScrollView take
        // min(intrinsic, cap): intrinsic while everything fits, scrolling
        // beyond (internal-task R2 keeps the first half of that rule).
        return ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: maxHeight ?? double.infinity,
          ),
          child: strip,
        );
      },
    );
  }
}

/// ---------------------------------------------------------------- rows

/// HistoryFirst runtime initialization banner (task 11-24 R2/R3), mounted
/// directly above the composer at a CONSTANT Column position: the slot itself
/// is always present and shrink-wraps when the runtime is ready, so the
/// composer's Element pairing never shifts (spec §8.1).
///
/// - `initializing`: light neutral bar (「初始化任务中」, official
///   `chat.placeholder.loading`).
/// - `failed`: danger bar with the classified reason (official
///   `chat.initialization.failed`) and the official 「重试」
///   (`chat.initialization.retry`) action; the page passes the failed
///   attempt id back verbatim on retry (design §2.3 R-02).
class _RuntimeInitBannerSlot extends StatelessWidget {
  final ConversationState? state;
  final bool retrying;
  final VoidCallback onRetry;

  const _RuntimeInitBannerSlot({
    required this.state,
    required this.retrying,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    final state = this.state;
    if (state == null) return const SizedBox.shrink();
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        final status = state.runtimeInitStatus;
        if (status == 'initializing') {
          return Container(
            key: const ValueKey('runtimeInitBanner'),
            width: double.infinity,
            color: ZInk.card(context).withValues(alpha: 0.70),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Row(
              children: [
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 1.5),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    tr(context, 'chat.runtimeInit.initializing'),
                    style: ZType.sub.copyWith(color: ZInk.soft(context)),
                  ),
                ),
              ],
            ),
          );
        }
        if (status == 'failed') {
          final reason = state.runtimeInitErrorMessage;
          return Material(
            key: const ValueKey('runtimeInitBanner'),
            color: ZColors.danger.withValues(alpha: 0.15),
            child: ListTile(
              dense: true,
              title: Text(
                tr(context, 'chat.runtimeInit.failed'),
                style: ZType.sub,
              ),
              subtitle: reason == null
                  ? null
                  : Text(
                      reason,
                      style: ZType.caption.copyWith(
                        color: ZInk.muted(context),
                      ),
                    ),
              trailing: TextButton(
                onPressed: retrying ? null : onRetry,
                child: Text(tr(context, 'chat.runtimeInit.retry')),
              ),
            ),
          );
        }
        return const SizedBox.shrink();
      },
    );
  }
}

/// Central placeholder while the Conversation V4 state has not arrived
/// (subscribe ack pending). Spinner plus two optional status lines: the
/// bridge-degraded copy while [degraded] is non-null, and — after a few
/// seconds — the slow-connection copy. Both describe state only; the ack
/// latency is unbounded so no countdown is promised.
class _LoadingPlaceholder extends StatefulWidget {
  final ValueListenable<String?>? degraded;

  const _LoadingPlaceholder({this.degraded});

  @override
  State<_LoadingPlaceholder> createState() => _LoadingPlaceholderState();
}

class _LoadingPlaceholderState extends State<_LoadingPlaceholder> {
  static const _slowHintAfter = Duration(seconds: 5);
  Timer? _slowTimer;
  bool _slow = false;
  bool _degraded = false;

  @override
  void initState() {
    super.initState();
    _slowTimer = Timer(_slowHintAfter, () {
      if (mounted) setState(() => _slow = true);
    });
    widget.degraded?.addListener(_onDegraded);
    _degraded = widget.degraded?.value != null;
  }

  void _onDegraded() {
    if (!mounted) return;
    setState(() => _degraded = widget.degraded?.value != null);
  }

  @override
  void didUpdateWidget(_LoadingPlaceholder old) {
    super.didUpdateWidget(old);
    if (old.degraded != widget.degraded) {
      old.degraded?.removeListener(_onDegraded);
      widget.degraded?.addListener(_onDegraded);
      _degraded = widget.degraded?.value != null;
    }
  }

  @override
  void dispose() {
    _slowTimer?.cancel();
    widget.degraded?.removeListener(_onDegraded);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const CircularProgressIndicator(),
        if (_degraded) ...[
          const SizedBox(height: 12),
          Text(
            tr(context, 'chat.load.bridgeRecovering'),
            style: TextStyle(color: ZInk.muted(context)),
          ),
        ],
        if (_slow) ...[
          const SizedBox(height: 4),
          Text(
            tr(context, 'chat.load.slowHint'),
            style: TextStyle(color: ZInk.faint(context)),
          ),
        ],
      ],
    );
  }
}

/// Banner driven by gateway link status: quiet when healthy, "reconnecting"
/// while the relay link is down mid-chat (a send may pause until recovery).
/// The kicked state has its own full-screen overlay further up the tree
/// (see _kickedOverlay) — this banner stays hidden there.
class _GatewayBanner extends StatelessWidget {
  final SessionLinkPort sessionLink;

  const _GatewayBanner({required this.sessionLink});

  @override
  Widget build(BuildContext context) {
    if (sessionLink.kicked || sessionLink.status != DeviceStatus.connecting) {
      return const SizedBox.shrink();
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      color: ZColors.warning.withValues(alpha: 0.15),
      child: Row(
        children: [
          const SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(strokeWidth: 1.5),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              tr(context, 'chat.reconnecting'),
              style: ZType.sub.copyWith(color: ZInk.soft(context)),
            ),
          ),
        ],
      ),
    );
  }
}

/// anchorRowId anchor plan (D9): which pending interactions anchor to a row
/// inside the HELD window, mapped to the turn-group index each anchor row
/// lives in (the ListView item layer — the cards render AFTER that group;
/// `assistantTurnParts` grouping stays untouched). Interactions with no
/// anchor or an anchor outside the window (history not loaded) are absent
/// from the plan and stay in the bottom [_PendingInteractions] list —
/// anchored ids and the bottom list are mutually exclusive. Same-anchor
/// interactions order by interactionId.
({Map<int, List<Map<String, dynamic>>> byGroup, Set<String> anchoredIds})
    anchoredInteractionPlan(
      List<List<Map<String, dynamic>>> groups,
      List<Map<String, dynamic>> interactions,
    ) {
  final groupOfRow = <int, int>{};
  for (var g = 0; g < groups.length; g++) {
    for (final row in groups[g]) {
      final id = row['rowId'];
      if (id is num) groupOfRow[id.toInt()] = g;
    }
  }
  final byGroup = <int, List<Map<String, dynamic>>>{};
  final anchoredIds = <String>{};
  final ordered = [...interactions]
    ..sort((a, b) => '${a['interactionId'] ?? ''}'.compareTo(
      '${b['interactionId'] ?? ''}',
    ));
  for (final interaction in ordered) {
    final id = interaction['interactionId'];
    if (id is! String || id.isEmpty) continue;
    final anchor = (interaction['anchorRowId'] as num?)?.toInt();
    final group = anchor == null ? null : groupOfRow[anchor];
    if (group == null) continue;
    (byGroup[group] ??= []).add(interaction);
    anchoredIds.add(id);
  }
  return (byGroup: byGroup, anchoredIds: anchoredIds);
}

/// Centered HH:mm separator between turns.
class _TimeDivider extends StatelessWidget {
  final String label;

  const _TimeDivider({required this.label});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Center(
        child: Text(
          label,
          style: ZType.caption.copyWith(color: ZInk.ghost(context)),
        ),
      ),
    );
  }
}

/// ---------------------------------------------------------------- bars

/// Running background-work counts by kind. bash/workflow come from the
/// snapshot `backgroundWorks` (the official composer grouping @314278500);
/// subagents come from the pooled running view. Used by the status strip's
/// activity pill, the management sheet and its auto-close gate — one source
/// of truth.
({int bash, int workflow, int subagent}) _runningWorkCounts(
  ConversationState state,
  List<Map<String, dynamic>> runningSubagents,
) {
  var bash = 0;
  var workflow = 0;
  for (final w in state.backgroundWorks) {
    if (w['status'] != 'running' || w['endedAt'] != null) continue;
    if (w['kind'] == 'bash') {
      bash++;
    } else if (w['kind'] == 'workflow') {
      workflow++;
    }
  }
  return (bash: bash, workflow: workflow, subagent: runningSubagents.length);
}

int _runningWorkTotal(({int bash, int workflow, int subagent}) counts) =>
    counts.bash + counts.workflow + counts.subagent;

/// Background-task management sheet (single entry, three partitions):
/// 终端 (bash) · 工作流 (workflow) · 子智能体 (subagents) — the front door
/// reversed from the 09-17 split (bash used to live on the works bar). The
/// subagent partition keeps every existing capability: live action tail,
/// 详情/停止 actions, ended rows from the parent window and 「加载更早」
/// paging back through rowsRange.
///
/// Subscription lifecycle: the sheet holds pooled child subscriptions for
/// its own lifetime (acquire on rebuild sync, release ALL on dispose) —
/// closing the sheet must never leak a feed reference (chat-conventions §7
/// Common Mistake).
class _BackgroundWorksSheet extends StatefulWidget {
  final ConversationState state;
  final ConversationPort conversation;

  /// Page-level navigation (ADR-0008 rule ii) — the agent drill-in.
  final ChatPageActions? actions;
  final SubagentFeed feed;

  /// Auto-close confirm window: once the whole running count stayed 0 this
  /// long (every background work terminal), the sheet closes itself.
  final Duration confirmWindow;

  const _BackgroundWorksSheet({
    required this.state,
    required this.conversation,
    this.actions,
    required this.feed,
    required this.confirmWindow,
  });

  @override
  State<_BackgroundWorksSheet> createState() => _BackgroundWorksSheetState();
}

class _BackgroundWorksSheetState extends State<_BackgroundWorksSheet> {
  /// childSessionIds this sheet currently holds in the pooled subscription.
  final Set<String> _held = {};

  /// Older `kind=='subagent'` rows collected through rowsRange paging
  /// (kept locally — paging from the sheet must not reshape the chat list).
  final List<Map<String, dynamic>> _older = [];

  bool _paging = false;
  bool _noMore = false;
  bool _seenRunning = false;

  /// Auto-close window — armed by [_reconcileAutoClose] once every
  /// background work went terminal; the still-empty re-check lives in the
  /// callback (the gate only decides the window elapsed).
  late final ConfirmGate _closeGate = ConfirmGate(
    window: widget.confirmWindow,
    onConfirmed: () {
      if (!mounted) return;
      if (_currentRunningTotal != 0) return;
      // A drill-in page (workflow detail) can sit above the sheet: pop()
      // would close that page instead. Remove the sheet's own route.
      final route = ModalRoute.of(context);
      if (route == null) return;
      final navigator = Navigator.of(context);
      if (route.isCurrent) {
        navigator.pop();
      } else {
        navigator.removeRoute(route);
      }
    },
  );

  /// Bash/workflow works with a live status (the snapshot `backgroundWorks`).
  List<Map<String, dynamic>> _runningWorks(String kind) => [
    for (final w in widget.state.backgroundWorks)
      if (w['kind'] == kind && w['status'] == 'running' && w['endedAt'] == null)
        w,
  ];

  /// R2 fallback run summaries (design 11-24 §3.2): the session mirror only
  /// covers its subscription window, so opening the sheet reads the desktop
  /// list once and merges it by `runId`. The mirror entry wins (live status
  /// and delta fields); the RPC only contributes runs the mirror lacks.
  final List<Map<String, dynamic>> _fallbackRuns = [];

  /// Guard of the one-shot R2 read (sheet opens once → read once; a second
  /// read on rebind is unnecessary because the mirror self-updates).
  bool _fallbackRunsLoaded = false;

  void _loadFallbackRuns() {
    if (_fallbackRunsLoaded) return;
    final sessionId = _sessionId;
    if (sessionId.isEmpty) return;
    _fallbackRunsLoaded = true;
    final conversation = widget.conversation;
    unawaited(
      conversation.fetchWorkflowRuns(sessionId, limit: 64).then<void>(
        (runs) {
          if (!mounted || runs.isEmpty) return;
          final mirrored = <String>{
            for (final raw in widget.state.workflowRuns.runs)
              '${raw['runId'] ?? ''}',
          };
          final missing = [
            for (final raw in runs)
              if (!mirrored.contains('${raw['runId'] ?? ''}')) raw,
          ];
          if (missing.isEmpty) return;
          setState(() => _fallbackRuns
            ..clear()
            ..addAll(missing));
        },
        onError: (Object _, StackTrace __) {},
      ),
    );
  }

  /// Mirror runs plus the RPC backfill, joined by `runId` (mirror maps keep
  /// priority through the key map) in mirror wire order followed by the
  /// backfill's arrival order.
  List<WorkflowRun> _mergedRuns() {
    final out = <String, WorkflowRun>{};
    for (final run in widget.state.workflowRuns.views) {
      out[run.runId] = run;
    }
    for (final raw in _fallbackRuns) {
      final run = WorkflowRun(raw);
      out.putIfAbsent(run.runId, () => run);
    }
    return out.values.toList();
  }

  /// Terminal workflow runs for the sheet's ended sub-section (design 11-03
  /// §5). A run already mirrored by a running work is excluded — the live
  /// row owns it (joined by `workId → runId`, else `toolCallId`). Wire order
  /// is preserved: a run snapshot carries no createdAt, so there is nothing
  /// to sort by and its arrival order is the only honest ordering.
  List<WorkflowRun> _endedWorkflowRuns(List<Map<String, dynamic>> running) {
    final runs = _mergedRuns();
    final byRunId = {for (final run in runs) run.runId: run};
    final byToolCallId = {
      for (final run in runs)
        if (run.toolCallId != null) run.toolCallId!: run,
    };
    final liveRunIds = <String>{};
    for (final w in running) {
      final workId = '${w['workId'] ?? w['id'] ?? ''}';
      if (workId.isEmpty) continue;
      final run = byRunId[workId] ?? byToolCallId[workId];
      if (run != null) liveRunIds.add(run.runId);
    }
    return [
      for (final run in runs)
        if (const {'completed', 'errored', 'stopped'}.contains(run.status) &&
            !liveRunIds.contains(run.runId))
          run,
    ];
  }

  int get _currentRunningTotal => _runningWorkTotal(
    _runningWorkCounts(
      widget.state,
      subagentsRunningView(widget.state, widget.feed),
    ),
  );

  String get _sessionId =>
      widget.state.snapshot?['sessionId'] as String? ?? '';

  /// N in「已全部加载 · 共 N 个」— the cross-window total.
  int get _totalCount {
    final ids = widget.state.subagentsInfo?['childSessionIds'];
    return ids is List ? ids.length : 0;
  }

  /// Reconciles pooled child subscriptions with the running rows on screen.
  void _syncSubscriptions(List<Map<String, dynamic>> running) {
    final wanted = {
      for (final a in running)
        if ((a['childSessionId'] as String? ?? '').isNotEmpty)
          a['childSessionId'] as String,
    };
    for (final id in wanted.difference(_held)) {
      widget.feed.acquire(id);
      _held.add(id);
    }
    for (final id in _held.difference(wanted)) {
      widget.feed.release(id);
      _held.remove(id);
    }
  }

  @override
  void dispose() {
    _closeGate.dispose();
    // Symmetric release: every acquire made while the sheet lived is undone
    // here, early-exit or not.
    for (final id in _held) {
      widget.feed.release(id);
    }
    _held.clear();
    super.dispose();
  }

  /// All-terminal auto close (PRD: same 3s confirm semantics as the pill).
  /// The "must have seen running first" rule stays here — the gate owns
  /// only the hold window. The verdict is the aggregate running count, not
  /// the subagent view alone: a live bash/workflow work keeps the sheet up.
  void _reconcileAutoClose(({int bash, int workflow, int subagent}) counts) {
    if (_runningWorkTotal(counts) > 0) {
      _seenRunning = true;
      _closeGate.observe(false);
      return;
    }
    if (_seenRunning) _closeGate.observe(true);
  }

  // ------------------------------------------------------------ paging

  /// Pages older parent-session rows and collects their subagent rows.
  /// Cursor = the smallest collected rowId (window rows included) — never
  /// the snapshot's placeholder `firstRowId` (see [ConversationState.oldestRowId]).
  Future<void> _loadEarlier() async {
    if (_paging || _noMore || _sessionId.isEmpty) return;
    setState(() => _paging = true);
    final state = widget.state;
    try {
      int? cursor = state.oldestRowId;
      for (final r in _older) {
        final id = (r['rowId'] as num?)?.toInt();
        if (id != null && (cursor == null || id < cursor)) cursor = id;
      }
      final res = await widget.conversation.conversationCommands.rowsRange(
        _sessionId,
        beforeRowId: cursor,
        limit: 60,
      );
      // Subscription identity guard (same rule as the viewport's settle): a
      // resubscribe swapped the state out from under this fetch — its page
      // belongs to a state nobody shows; drop it silently.
      if (res is Map && state != widget.state) {
        debugPrint('[sheet] drop page: state replaced (resubscribe)');
        return;
      }
      if (res is! Map) {
        _noMore = true;
        return;
      }
      // Response order is preserved (sortOldestFirst: false): the sheet
      // filters kind=='subagent' rows in arrival order and tracks its own
      // min-rowId cursor below — no state writeback, results stay sheet-
      // local (chat-conventions §7.3).
      final page = parseRowsRangeResponse(
        res,
        state: state,
        sortOldestFirst: false,
      );
      // The rows are immutable log entries — an epoch drift does not
      // invalidate them (round 23; same rule as the viewport's settle):
      // toast as a trace, then apply the page anyway.
      if (!page.epochMatches) {
        if (mounted) _toast(tr(context, 'chat.loadOlder.stale'));
      }
      final hasMore = page.hasMore;
      final rows = page.rows;
      if (rows == null || rows.isEmpty) {
        _noMore = hasMore != true;
        return;
      }
      final existing = _older
          .map((r) => (r['rowId'] as num?)?.toInt())
          .toSet();
      for (final row in rows) {
        if (row['kind'] != 'subagent') continue;
        if (existing.add((row['rowId'] as num?)?.toInt())) {
          _older.add(row);
        }
      }
      if (hasMore != true) _noMore = true;
    } catch (e) {
      if (mounted) _toast(trP(context, 'chat.loadOlder.failed', ['$e']));
    } finally {
      if (mounted) setState(() => _paging = false);
    }
  }

  // ------------------------------------------------------------ stop

  /// Stop confirm aligned with the detail page's dialog (chat.agents.stop*).
  Future<void> _confirmStop(Map<String, dynamic> agent) async {
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr(dialogContext, 'chat.agents.stop')),
        content: Text(tr(dialogContext, 'chat.agents.stopConfirm')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(tr(dialogContext, 'common.cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(tr(dialogContext, 'chat.agents.stop')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    // `agentId` is the running entry's work id (live-probed 2026-09-13);
    // some builds surface it as workId.
    final workId = '${agent['agentId'] ?? agent['workId'] ?? ''}';
    if (workId.isEmpty || _sessionId.isEmpty) return;
    try {
      await widget.conversation.conversationCommands.cancelBackgroundWork(_sessionId, workId);
    } catch (e) {
      if (!mounted) return;
      _toast(
        e is CommandSuspendedException
            ? tr(context, 'chat.suspend.pending')
            : '$e',
      );
    }
  }

  void _toast(String message) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  // ------------------------------------------------------------ data

  /// Ended subagent rows: parent-window rows plus older collected ones,
  /// deduped by childSessionId, running entries excluded, terminal view
  /// applied, newest first.
  List<Map<String, dynamic>> _endedRows() {
    final liveIds = {
      for (final a in subagentsRunningView(widget.state, widget.feed))
        '${a['childSessionId'] ?? ''}',
    };
    final seen = <String>{};
    final out = <Map<String, dynamic>>[];
    final candidates = [
      ...widget.state.rows,
      ..._older,
    ];
    for (final row in candidates) {
      if (row['kind'] != 'subagent') continue;
      final sid = '${row['childSessionId'] ?? ''}';
      if (liveIds.contains(sid) || sid.isEmpty || !seen.add(sid)) continue;
      final status = widget.feed.effectiveStatus(sid, '${row['status'] ?? ''}');
      if (!subagentTerminalStatuses.contains(status)) continue;
      out.add(row);
    }
    out.sort(
      (a, b) => ((b['rowId'] as num?) ?? 0).compareTo((a['rowId'] as num?) ?? 0),
    );
    return out;
  }

  // ------------------------------------------------------------ ui

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([
        widget.state,
        widget.feed,
        widget.conversation,
      ]),
      builder: (context, _) {
        // R2 fallback: one desktop read per sheet open backfills the runs
        // the subscription-window mirror does not carry.
        _loadFallbackRuns();
        final running = subagentsRunningView(widget.state, widget.feed);
        _syncSubscriptions(running);
        final counts = _runningWorkCounts(widget.state, running);
        _reconcileAutoClose(counts);
        final ended = _endedRows();
        final bash = _runningWorks('bash');
        final endedBash = endedFailedBashWorks(widget.state);
        final workflow = _runningWorks('workflow');
        final endedWorkflow = _endedWorkflowRuns(workflow);
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.78,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildHeader(context),
                  if (bash.isNotEmpty || endedBash.isNotEmpty) ...[
                    _buildSectionLabel(
                      context,
                      'chat.bgSheet.sectionTerminal',
                      bash.length + endedBash.length,
                    ),
                    for (final w in bash) _buildWorkItem(context, w),
                    if (endedBash.isNotEmpty) ...[
                      _buildSectionLabel(
                        context,
                        'chat.subagentSheet.sectionEnded',
                      ),
                      for (final w in endedBash)
                        _buildEndedWorkItem(context, w),
                    ],
                  ],
                  if (workflow.isNotEmpty || endedWorkflow.isNotEmpty) ...[
                    _buildSectionLabel(
                      context,
                      'chat.bgSheet.sectionWorkflow',
                      workflow.length + endedWorkflow.length,
                    ),
                    for (final w in workflow) _buildWorkflowItem(context, w),
                    if (endedWorkflow.isNotEmpty) ...[
                      _buildSectionLabel(
                        context,
                        'chat.subagentSheet.sectionEnded',
                      ),
                      for (final run in endedWorkflow)
                        _buildEndedWorkflowItem(context, run),
                    ],
                  ],
                  if (running.isNotEmpty || ended.isNotEmpty) ...[
                    _buildSectionLabel(
                      context,
                      'chat.subagentSheet.title',
                      running.length + ended.length,
                    ),
                    if (running.isNotEmpty) ...[
                      _buildSectionLabel(
                        context,
                        'chat.subagentSheet.sectionRunning',
                      ),
                      for (final a in running) _buildRunItem(context, a),
                    ],
                    if (ended.isNotEmpty) ...[
                      _buildSectionLabel(
                        context,
                        'chat.subagentSheet.sectionEnded',
                      ),
                      for (final row in ended) _buildEndedItem(context, row),
                    ],
                  ],
                  const SizedBox(height: 8),
                  _buildLoadMore(context),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildHeader(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(0, 4, 0, 6),
      child: Row(
        children: [
          Text(
            tr(context, 'chat.bgSheet.title'),
            style: ZType.heading.copyWith(color: ZInk.solid(context)),
          ),
          const Spacer(),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: tr(context, 'common.close'),
            icon: Icon(ZSymbols.close, size: 18, color: ZInk.muted(context)),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionLabel(BuildContext context, String key, [int? count]) {
    final label = tr(context, key);
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 2),
      child: Row(
        children: [
          Text(
            count == null ? label : '$label · $count',
            style: ZType.caption.copyWith(color: ZInk.muted(context)),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Container(height: 1, color: ZInk.divider(context)),
          ),
        ],
      ),
    );
  }

  /// Cancels one bash/workflow work record (`cancelBackgroundWork`); a
  /// cancelled work is only removed from the management surface, the
  /// underlying process keeps running (chat-conventions §7.2).
  void _cancelWork(Map<String, dynamic> work) {
    final workId = '${work['workId'] ?? work['id'] ?? ''}';
    if (workId.isEmpty || _sessionId.isEmpty) return;
    // The command is fire-and-forget: attach the catch to the returned
    // future (a try/catch around the un-awaited call never fired).
    unawaited(
      widget.conversation.conversationCommands
          .cancelBackgroundWork(_sessionId, workId)
          .then<void>(
            (_) {},
            onError: (Object e, StackTrace stack) {
              if (mounted) {
                _toast(
                  e is CommandSuspendedException
                      ? tr(context, 'chat.suspend.pending')
                      : '$e',
                );
              }
            },
          ),
    );
  }

  /// One running bash work row: spinner + title + elapsed + ✕ (direct
  /// cancel — the retired works bar's behavior, no confirm). A bash row
  /// additionally offers the live output entry (R3) while the desktop
  /// serves `backgroundBashOutputV4`.
  Widget _buildWorkItem(BuildContext context, Map<String, dynamic> work) {
    final title = '${work['title'] ?? work['kind'] ?? ''}';
    final workId = '${work['workId'] ?? work['id'] ?? ''}';
    final canViewOutput = work['kind'] == 'bash' &&
        workId.isNotEmpty &&
        widget.conversation.backgroundBashOutputSupported;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          const SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(strokeWidth: 1.5),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ZType.body.copyWith(color: ZInk.solid(context)),
            ),
          ),
          if (canViewOutput)
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                minimumSize: Size.zero,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () => _showBashOutput(context, workId),
              child: Text(
                tr(context, 'chat.bgSheet.viewOutput'),
                style: ZType.caption,
              ),
            ),
          _SheetElapsed(startedAt: work['startedAt'] as num?),
          IconButton(
            icon: Icon(ZSymbols.close, size: 14, color: ZInk.muted(context)),
            tooltip: tr(context, 'chat.bgSheet.cancelWork'),
            visualDensity: VisualDensity.compact,
            onPressed: () => _cancelWork(work),
          ),
        ],
      ),
    );
  }

  /// Live output sheet of one bash work item (R3). A second modal over the
  /// management sheet; the poller owns its own timer for its lifetime.
  void _showBashOutput(BuildContext context, String workId) {
    showZSheet<void>(
      context,
      useRootNavigator: false,
      isScrollControlled: true,
      builder: (sheetContext) => zSheetScaffold(
        sheetContext,
        maxHeightFactor: 0.6,
        child: _BackgroundBashOutputSheet(
          conversation: widget.conversation,
          sessionId: _sessionId,
          workId: workId,
        ),
      ),
    );
  }

  /// One running workflow row: the snapshot `backgroundWorks` entry is the
  /// row authority; the session's `workflowRuns` mirror supplies progress
  /// when a run joins by workId/runId (best-effort — the wire carries no
  /// explicit backgroundWorks↔run link; real-device shape check pending).
  /// The whole row opens the read-only detail page when a mirror run exists;
  /// the ✕ keeps owning the right column (gesture-arena inner win).
  Widget _buildWorkflowItem(BuildContext context, Map<String, dynamic> work) {
    final title = '${work['title'] ?? ''}';
    final workId = '${work['workId'] ?? work['id'] ?? ''}';
    final runs = widget.state.workflowRuns;
    final run = runs.byRunId(workId) ?? runs.byToolCallId(workId);
    final open = widget.actions?.openWorkflowRun;
    return ZPressRow(
      // Link rows sit on the sheet's card surface: one step up = tile.
      onTap: run == null || open == null
          ? null
          : () => open(
                context,
                runId: run.runId,
                title: title.isEmpty ? null : title,
                workStartedAt: (work['startedAt'] as num?)?.toInt(),
                workEndedAt: (work['endedAt'] as num?)?.toInt(),
              ),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 1.5),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ZType.body.copyWith(color: ZInk.solid(context)),
                  ),
                ),
                _SheetElapsed(startedAt: work['startedAt'] as num?),
                IconButton(
                  icon: Icon(ZSymbols.close, size: 14, color: ZInk.muted(context)),
                  tooltip: tr(context, 'chat.bgSheet.cancelWork'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _cancelWork(work),
                ),
              ],
            ),
            if (run != null)
              Padding(
                padding: const EdgeInsets.only(left: 20, top: 2),
                child: Text(
                  trP(context, 'chat.bgSheet.workflowProgress', [
                    '${run.nodesSettled}',
                    '${run.nodesTotal}',
                    '${run.actorsCount}',
                  ]),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ZType.caption.copyWith(color: ZInk.soft(context)),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// One ended workflow row (design 11-03 §5): status glyph + resolved name
  /// + a `settled/total nodes · N agents` caption (zero parts omitted).
  /// The whole row opens the read-only detail page; the mirror carries no
  /// work timestamps, so the page gets null bounds (no fabricated elapsed).
  Widget _buildEndedWorkflowItem(BuildContext context, WorkflowRun run) {
    final (icon, color) = switch (run.status) {
      'completed' => (ZSymbols.check, ZInk.successTone(context)),
      'errored' => (ZSymbols.close, ZInk.dangerTone(context)),
      _ => (ZSymbols.stop, ZInk.warningTone(context)),
    };
    final name = workflowRunName(
          rows: widget.state.rows,
          runId: run.runId,
          toolCallId: run.toolCallId,
        ) ??
        tr(context, 'chat.workflowDetail.titleFallback');
    final parts = <String>[
      if (run.nodesTotal > 0)
        trP(context, 'chat.workflowCard.steps', [
          '${run.nodesSettled}',
          '${run.nodesTotal}',
        ]),
      if (run.actorsCount > 0)
        trP(context, 'chat.workflowCard.agents', ['${run.actorsCount}']),
    ];
    final open = widget.actions?.openWorkflowRun;
    return ZPressRow(
      onTap: open == null
          ? null
          : () => open(context, runId: run.runId, title: name),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 9),
        child: Row(
          children: [
            Icon(icon, size: 14, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ZType.body.copyWith(color: ZInk.solid(context)),
                  ),
                  if (parts.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        parts.join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ZType.caption.copyWith(
                          color: ZInk.soft(context),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Icon(ZSymbols.chevron_right, size: 14, color: ZInk.ghost(context)),
          ],
        ),
      ),
    );
  }

  /// One running row (mock .run-item, official-aligned + user revisions):
  /// static agent glyph + 2-line title + live action tail + elapsed, the
  /// WHOLE row opens the detail page; a red icon-only stop button owns the
  /// right-most column (gesture-arena inner win = the official overlay's
  /// stopPropagation), still behind the confirm dialog.
  Widget _buildRunItem(BuildContext context, Map<String, dynamic> agent) {
    final title = '${agent['title'] ?? agent['subagentType'] ?? ''}';
    final sid = '${agent['childSessionId'] ?? ''}';
    final tail = subagentActionText(context, widget.feed.childState(sid));
    return ZPressRow(
      onTap: sid.isEmpty || widget.actions?.openSubagent == null
          ? null
          : () => widget.actions!.openSubagent!(
                context,
                widget.feed,
                childSessionId: sid,
                title: '${agent['title'] ?? ''}',
                subagentType: agent['subagentType'] as String?,
                workId: '${agent['agentId'] ?? agent['workId'] ?? ''}',
                parentSessionId: _sessionId,
                running: true,
                confirmWindow: widget.confirmWindow,
                stopControl: subagentStopControlOf(agent),
              ),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(
                ZSymbols.smart_toy,
                size: 17,
                color: ZInk.muted(context),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: ZType.body.copyWith(color: ZInk.solid(context)),
                  ),
                  if (tail != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        tail,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ZType.caption.copyWith(
                          color: ZInk.soft(context),
                        ),
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: _SheetElapsed(startedAt: agent['startedAt'] as num?),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            IconButton(
              tooltip: tr(context, 'chat.agents.stop'),
              icon: Icon(
                ZSymbols.stop_circle,
                color: ZInk.dangerTone(context),
              ),
              onPressed: () => _confirmStop(agent),
            ),
          ],
        ),
      ),
    );
  }

  /// One ended row: status glyph + title, whole row opens the detail page
  /// (mock .end-item).
  Widget _buildEndedItem(BuildContext context, Map<String, dynamic> row) {
    final sid = '${row['childSessionId'] ?? ''}';
    final status = widget.feed.effectiveStatus(sid, '${row['status'] ?? ''}');
    final (icon, color, wordKey) = switch (status) {
      'success' => (
          ZSymbols.check,
          ZInk.successTone(context),
          'chat.subagent.status.success',
        ),
      'error' || 'failed' || 'denied' => (
          ZSymbols.close,
          ZInk.dangerTone(context),
          'chat.subagent.status.failed',
        ),
      _ => (
          ZSymbols.block,
          ZInk.warningTone(context),
          'chat.subagentSheet.status.stopped',
        ),
    };
    final title = '${row['summaryText'] ?? row['subagentType'] ?? ''}';
    return ZPressRow(
      onTap: sid.isEmpty || widget.actions?.openSubagent == null
          ? null
          : () => widget.actions!.openSubagent!(
                context,
                widget.feed,
                childSessionId: sid,
                subagentType: row['subagentType'] as String?,
                workId: row['workId'] as String?,
                parentSessionId: _sessionId,
                confirmWindow: widget.confirmWindow,
              ),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 9),
        child: Row(
          children: [
            Icon(icon, size: 14, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ZType.body.copyWith(color: ZInk.solid(context)),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              tr(context, wordKey),
              style: ZType.caption.copyWith(color: ZInk.faint(context)),
            ),
            Icon(ZSymbols.chevron_right, size: 14, color: ZInk.ghost(context)),
          ],
        ),
      ),
    );
  }

  /// One ended terminal-task row (activity-ended-rows design §6.3): status
  /// glyph + title + status word, no arrow and no tap. Same shape and type
  /// scale as [_buildEndedItem]; the copy reuses the subagent status words.
  Widget _buildEndedWorkItem(BuildContext context, Map<String, dynamic> work) {
    final failed = work['status'] == 'failed';
    final (icon, color, wordKey) = failed
        ? (
            ZSymbols.close,
            ZInk.dangerTone(context),
            'chat.subagent.status.failed',
          )
        : (
            ZSymbols.stop,
            ZInk.warningTone(context),
            'chat.subagentSheet.status.stopped',
          );
    final title = '${work['title'] ?? work['kind'] ?? ''}';
    return Padding(
      key: ValueKey('bg-ended-${work['workId'] ?? work['title'] ?? ''}'),
      padding: const EdgeInsets.symmetric(vertical: 9),
      child: Row(
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ZType.body.copyWith(color: ZInk.solid(context)),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            tr(context, wordKey),
            style: ZType.caption.copyWith(color: ZInk.faint(context)),
          ),
        ],
      ),
    );
  }

  Widget _buildLoadMore(BuildContext context) {
    if (_noMore) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Center(
          child: Text(
            trP(context, 'chat.subagentSheet.allLoaded', ['$_totalCount']),
            style: ZType.caption.copyWith(color: ZInk.muted(context)),
          ),
        ),
      );
    }
    return Center(
      child: TextButton.icon(
        onPressed: _paging ? null : _loadEarlier,
        icon: _paging
            ? const SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 1.5),
              )
            : const Icon(ZSymbols.history, size: 14),
        label: Text(
          tr(context, 'chat.subagentSheet.loadMore'),
          style: ZType.sub,
        ),
      ),
    );
  }
}

/// Live output of one background bash work item (task 11-24-alignment-core-
/// gaps R3): polls `backgroundBashOutputV4` immediately and then once a
/// second while the desktop keeps answering `status: 'running'`. The poll
/// stops on the terminal answer, on an unsupported verdict (dedicated copy;
/// the session also latches its "view output" entry off), on any other
/// `kind` and on the first error. The timer belongs to this State and is
/// always cancelled in [dispose]; every post-await branch checks [mounted]
/// before touching state or copy.
class _BackgroundBashOutputSheet extends StatefulWidget {
  final ConversationPort conversation;
  final String sessionId;
  final String workId;

  const _BackgroundBashOutputSheet({
    required this.conversation,
    required this.sessionId,
    required this.workId,
  });

  @override
  State<_BackgroundBashOutputSheet> createState() =>
      _BackgroundBashOutputSheetState();
}

class _BackgroundBashOutputSheetState extends State<_BackgroundBashOutputSheet> {
  /// The official cadence (research core-gaps §R3.1): one read per second,
  /// no push subscription.
  static const _pollInterval = Duration(seconds: 1);

  Timer? _timer;

  /// One read at a time — a slow answer must not stack polls.
  bool _inFlight = false;

  bool _unsupported = false;
  bool _failed = false;
  String _status = '';
  String _output = '';

  @override
  void initState() {
    super.initState();
    _poll();
    _timer = Timer.periodic(_pollInterval, (_) => _poll());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _timer = null;
    super.dispose();
  }

  void _stopPolling() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _poll() async {
    if (_inFlight) return;
    _inFlight = true;
    try {
      final res = await widget.conversation.readBackgroundBashOutput(
        widget.sessionId,
        widget.workId,
      );
      if (!mounted) return;
      if (res.isUnsupported) {
        _stopPolling();
        setState(() => _unsupported = true);
        return;
      }
      if (!res.isOutput) {
        // The work item is gone / unobservable on the desktop.
        _stopPolling();
        setState(() => _failed = true);
        return;
      }
      setState(() {
        _status = res.status;
        _output = res.output;
      });
      if (!res.isRunning) _stopPolling();
    } catch (_) {
      if (!mounted) return;
      _stopPolling();
      setState(() => _failed = true);
    } finally {
      _inFlight = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ZSpacing.screen,
        0,
        ZSpacing.screen,
        ZSpacing.screen,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  tr(context, 'chat.bgSheet.outputTitle'),
                  style: ZType.heading.copyWith(color: ZInk.solid(context)),
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: tr(context, 'common.close'),
                icon: Icon(
                  ZSymbols.close,
                  size: 18,
                  color: ZInk.muted(context),
                ),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          if (_unsupported)
            Text(
              tr(context, 'chat.bgSheet.outputUnsupported'),
              style: ZType.sub.copyWith(color: ZInk.muted(context)),
            )
          else if (_failed)
            Text(
              tr(context, 'chat.bgSheet.outputFailed'),
              style: ZType.sub.copyWith(color: ZInk.muted(context)),
            )
          else ...[
            Row(
              children: [
                if (_status.isEmpty)
                  Text(
                    tr(context, 'chat.preview.loading'),
                    style: ZType.caption.copyWith(color: ZInk.muted(context)),
                  )
                else ...[
                  if (_status == 'running') ...[
                    const SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 1.5),
                    ),
                    const SizedBox(width: 6),
                  ],
                  Text(
                    _status == 'running'
                        ? tr(context, 'chat.bgSheet.outputStatusRunning')
                        : tr(context, 'chat.bgSheet.outputStatusEnded'),
                    style: ZType.caption.copyWith(color: ZInk.muted(context)),
                  ),
                ],
              ],
            ),
            if (_output.isNotEmpty) ...[
              const SizedBox(height: 8),
              SelectableText(
                _output,
                style: ZType.sub.copyWith(color: ZInk.solid(context)),
              ),
            ],
          ],
        ],
      ),
    );
  }
}

/// Hook-review prompt of the composer entry (R4, design 11-24 §4): the
/// pending count in the body, dismiss / review as the two actions. Its
/// buttons pop the sheet first and then run their callback.
class _WorkspaceHookSheet extends StatelessWidget {
  final int pendingCount;
  final VoidCallback onDismiss;
  final VoidCallback onReview;

  const _WorkspaceHookSheet({
    required this.pendingCount,
    required this.onDismiss,
    required this.onReview,
  });

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(0, 4, 0, 10),
              child: Text(
                trP(context, 'chat.hookPending.message', ['$pendingCount']),
                style: ZType.body.copyWith(color: ZInk.solid(context)),
              ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: onDismiss,
                  child: Text(tr(context, 'chat.hookPending.dismiss')),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: onReview,
                  child: Text(tr(context, 'chat.hookPending.review')),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Compact ghost/danger action button of the management sheet (mock
/// .btn-ghost / .btn-stop).
/// Elapsed mm:ss of a running sheet row (1s cadence — the mock shows
/// second-precision durations).
class _SheetElapsed extends StatefulWidget {
  final num? startedAt;

  const _SheetElapsed({this.startedAt});

  @override
  State<_SheetElapsed> createState() => _SheetElapsedState();
}

class _SheetElapsedState extends State<_SheetElapsed> {
  Timer? _timer;
  DateTime _now = DateTime.now();

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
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
    final secs = (_now.millisecondsSinceEpoch - started) ~/ 1000;
    final m = secs ~/ 60;
    final s = secs % 60;
    final label = m <= 0
        ? trP(context, 'chat.time.secOnly', ['$s'])
        : trP(context, 'chat.time.minSec', ['$m', '$s']);
    return Text(
      label,
      style: ZType.sub.copyWith(
        color: ZInk.muted(context),
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
  }
}

class _QueueBar extends StatelessWidget {
  final ConversationState state;
  final ConversationPort conversation;

  const _QueueBar({required this.state, required this.conversation});

  @override
  Widget build(BuildContext context) {
    final items = state.queueItems;
    if (items.isEmpty) return const SizedBox.shrink();
    final sessionId = state.snapshot?['sessionId'] as String? ?? '';
    return Container(
      margin: const EdgeInsets.fromLTRB(14, 4, 14, 0),
      padding: const EdgeInsets.all(10),
      // The queue is a neutral sub-surface inside the composer
      // area — no accent tint. ZInk.tile's contract names the queue directly.
      decoration: BoxDecoration(
        color: ZInk.tile(context),
        borderRadius: BorderRadius.circular(ZRadius.tile),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(ZSymbols.queue,
                  size: 14, color: ZInk.muted(context)),
              const SizedBox(width: 6),
              Text(
                trP(context, 'chat.queue.count', ['${items.length}']),
                style: ZType.sub.copyWith(color: ZInk.muted(context)),
              ),
              const Spacer(),
              InkWell(
                onTap: () async {
                  final previous = state.autoDrain;
                  final next = !previous;
                  state.optimisticPatch({
                    'queue': {...?state.queue, 'autoDrain': next},
                  });
                  try {
                    await conversation.conversationCommands
                        .setAutoDrain(sessionId, next);
                  } catch (e) {
                    // B-06: a rejected switch must not stay flipped — the
                    // optimistic value rolls back to the pre-tap one.
                    state.optimisticPatch({
                      'queue': {...?state.queue, 'autoDrain': previous},
                    });
                    if (!context.mounted) return;
                    _toastQueueFailure(context, 'setAutoDrain', e);
                  }
                },
                child: Text(
                  state.autoDrain
                      ? tr(context, 'chat.queue.autoOn')
                      : tr(context, 'chat.queue.autoOff'),
                  style: ZType.caption.copyWith(color: ZInk.muted(context)),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          // Each queued message is its own pill row with
          // a drag handle (⋮⋮) for reordering — no up/down arrows.
          ReorderableListView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            padding: EdgeInsets.zero,
            buildDefaultDragHandles: false,
            itemCount: items.length,
            onReorderItem: (oldIndex, newIndex) {
              if (newIndex == oldIndex) return;
              // onReorderItem's newIndex is the post-removal insert position;
              // map it onto the web's beforeQueueItemId semantics.
              final before = newIndex > oldIndex ? newIndex + 1 : newIndex;
              _reorder(context, sessionId, items, oldIndex,
                  before >= items.length ? null : before);
            },
            itemBuilder: (context, i) {
              return Padding(
                key: ValueKey('${items[i]['queueItemId']}'),
                padding: EdgeInsets.only(bottom: i == items.length - 1 ? 0 : 4),
                child: Container(
                  decoration: BoxDecoration(
                    color: ZInk.card(context),
                    borderRadius: BorderRadius.circular(ZRadius.field),
                  ),
                  child: Row(
                    children: [
                      ReorderableDragStartListener(
                        index: i,
                        child: SizedBox(
                          width: 36,
                          height: 44,
                          child: Icon(ZSymbols.drag_indicator,
                              size: 18, color: ZInk.ghost(context)),
                        ),
                      ),
                      Expanded(
                        child: Text(
                          '${items[i]['text'] ?? ''}',
                          style: ZType.sub.copyWith(color: ZInk.soft(context)),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      _QueueAction(
                        icon: ZSymbols.play_arrow,
                        tooltip: tr(context, 'chat.queue.sendNow'),
                        onTap: () => _sendQueuedNow(
                            context, sessionId, items[i], i),
                        // availability.sendQueuedNow (task 11-24 R3).
                        enabled: state.isActionAllowed('sendQueuedNow'),
                      ),
                      _QueueAction(
                        icon: ZSymbols.edit,
                        tooltip: tr(context, 'chat.queue.edit'),
                        onTap: () => _edit(context, sessionId, items[i]),
                        // availability.queueEdit (task 11-24 R3).
                        enabled: state.isActionAllowed('queueEdit'),
                      ),
                      _QueueAction(
                        icon: ZSymbols.close,
                        tooltip: tr(context, 'devices.menu.delete'),
                        onTap: () async {
                          final id = '${items[i]['queueItemId']}';
                          final confirmed = await showDialog<bool>(
                            context: context,
                            useRootNavigator: false,
                            builder: (context) => AlertDialog(
                              title: Text(tr(context, 'chat.queue.delete.title')),
                              content: Text(
                                '${items[i]['text'] ?? ''}',
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(context, false),
                                  child: Text(tr(context, 'devices.add.cancel')),
                                ),
                                FilledButton(
                                  style: FilledButton.styleFrom(
                                    backgroundColor: ZColors.danger,
                                  ),
                                  onPressed: () => Navigator.pop(context, true),
                                  child: Text(
                                    tr(context, 'devices.delete.confirm'),
                                  ),
                                ),
                              ],
                            ),
                          );
                          if (confirmed != true) return;
                          // B-06: the row is hidden optimistically; a failed
                          // command re-inserts it where it was.
                          state.optimisticRemoveQueueItem(id);
                          try {
                            await conversation.conversationCommands
                                .deleteQueueItem(sessionId, id);
                          } catch (e) {
                            state.restoreQueueItem(items[i], index: i);
                            if (!context.mounted) return;
                            _toastQueueFailure(context, 'deleteQueueItem', e);
                          }
                        },
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  /// send-now: hide the row optimistically, then re-insert it at
  /// [index] when the command is rejected (B-06).
  Future<void> _sendQueuedNow(
    BuildContext context,
    String sessionId,
    Map<String, dynamic> item,
    int index,
  ) async {
    state.optimisticRemoveQueueItem('${item['queueItemId']}');
    try {
      await conversation.conversationCommands
          .sendQueuedNow(sessionId, '${item['queueItemId']}');
    } catch (e) {
      state.restoreQueueItem(item, index: index);
      if (!context.mounted) return;
      _toastQueueFailure(context, 'sendQueuedNow', e);
    }
  }

  /// Failure toast for the held-queue commands: the same copy chain as the
  /// page's `_run` catch (known transport shapes get plain language,
  /// everything else reads 「操作失败: …」).
  void _toastQueueFailure(BuildContext context, String command, Object error) {
    debugPrint('[chat] $command: $error');
    if (error is CommandSuspendedException) {
      // The optimistic rollback at each call site already ran; the ledger
      // still owns the command's retry, so the row reports a suspension
      // rather than a failed operation.
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr(context, 'chat.suspend.pending'))),
      );
      return;
    }
    final locale = localeOf(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          trP(context, 'chat.op.failed', [
            commandErrorCopy('$error', locale) ??
                businessErrorCopy('$error', locale) ??
                '$error',
          ]),
        ),
      ),
    );
  }

  /// Drag-to-reorder: the same `reorderQueueItem
  /// {queueItemId, beforeQueueItemId|null}` command, driven by the
  /// drag handle on each queued row.
  /// [targetIndex] is the index the item should occupy after the move;
  /// `null` moves it to the end.
  ///
  /// No optimistic projection here (the list order comes from the
  /// snapshot), so a rejection has nothing to roll back — it only needs
  /// the failure toast (B-06).
  void _reorder(
    BuildContext context,
    String sessionId,
    List<Map<String, dynamic>> items,
    int index,
    int? targetIndex,
  ) {
    if (targetIndex != null && (targetIndex < 0 || targetIndex > items.length)) {
      return;
    }
    final id = '${items[index]['queueItemId']}';
    final String? beforeId;
    if (targetIndex == null) {
      beforeId = null;
    } else if (targetIndex == items.length) {
      beforeId = null;
    } else {
      beforeId = '${items[targetIndex]['queueItemId']}';
    }
    _runReorder(context, sessionId, id, beforeId);
  }

  Future<void> _runReorder(
    BuildContext context,
    String sessionId,
    String id,
    String? beforeId,
  ) async {
    try {
      await conversation.conversationCommands
          .reorderQueueItem(sessionId, id, beforeId);
    } catch (e) {
      if (!context.mounted) return;
      _toastQueueFailure(context, 'reorderQueueItem', e);
    }
  }

  Future<void> _edit(
    BuildContext context,
    String sessionId,
    Map<String, dynamic> item,
  ) async {
    final controller = TextEditingController(text: '${item['text'] ?? ''}');
    final text = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr(context, 'chat.queue.edit.title')),
        content: TextField(
          controller: controller,
          maxLines: 4,
          decoration: const InputDecoration(border: OutlineInputBorder()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(tr(context, 'devices.add.cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: Text(tr(context, 'devices.rename.save')),
          ),
        ],
      ),
    );
    controller.dispose();
    if (text == null || text.isEmpty) return;
    final previousText = '${item['text'] ?? ''}';
    // Optimistic text update; server queue patch confirms. A rejection
    // restores the pre-edit text (B-06).
    _patchQueueItemText('${item['queueItemId']}', text);
    try {
      await conversation.conversationCommands
          .editQueueItem(sessionId, '${item['queueItemId']}', text);
    } catch (e) {
      _patchQueueItemText('${item['queueItemId']}', previousText);
      if (!context.mounted) return;
      _toastQueueFailure(context, 'editQueueItem', e);
    }
  }

  /// Rewrites one held-queue row's text through the snapshot (optimistic
  /// write and its rollback share this shape).
  void _patchQueueItemText(String queueItemId, String text) {
    final q = state.queue;
    if (q == null || q['items'] is! List) return;
    final items = [
      for (final i in q['items'] as List)
        if (i is Map && '${i['queueItemId']}' == queueItemId)
          {...i, 'text': text}
        else
          i,
    ];
    state.optimisticPatch({
      'queue': {...q, 'items': items},
    });
  }
}

class _QueueAction extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  /// Session availability (task 11-24 R3): false greys the button and drops
  /// its tap handler (`availability.queueEdit` / `sendQueuedNow`).
  final bool enabled;

  const _QueueAction({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: Icon(
        icon,
        size: 16,
        color: enabled ? ZInk.muted(context) : ZInk.ghost(context),
      ),
      tooltip: tooltip,
      onPressed: enabled ? onTap : null,
      visualDensity: VisualDensity.compact,
    );
  }
}

/// Locally-queued replayable messages (3.12.3 `web-remote-replayable`):
/// sendText failures at bridge level, waiting for recovery to be enqueued.
/// pendingCommands card semantics — one pill row per message with
/// the first content line, the current state and an undo action (local
/// removal + idempotent `cancelTaskCommand`).
class _ReplayableQueueBar extends StatelessWidget {
  final ReplayableCommandQueue queue;

  const _ReplayableQueueBar({required this.queue});

  @override
  Widget build(BuildContext context) {
    final items = queue.items;
    if (items.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.fromLTRB(14, 4, 14, 0),
      padding: const EdgeInsets.all(10),
      // Same neutral sub-surface as the held queue bar (_QueueBar).
      decoration: BoxDecoration(
        color: ZInk.tile(context),
        borderRadius: BorderRadius.circular(ZRadius.tile),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < items.length; i++)
            Padding(
              padding: EdgeInsets.only(bottom: i == items.length - 1 ? 0 : 4),
              child: Container(
                padding: const EdgeInsets.fromLTRB(10, 2, 2, 2),
                decoration: BoxDecoration(
                  color: ZInk.card(context),
                  borderRadius: BorderRadius.circular(ZRadius.field),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            items[i].content,
                            style: ZType.sub.copyWith(
                              color: ZInk.soft(context),
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          Text(
                            switch (items[i].state) {
                              ReplayableQueueItemState.queued =>
                                tr(context, 'chat.replayable.queued'),
                              ReplayableQueueItemState.sending =>
                                tr(context, 'chat.replayable.sending'),
                              ReplayableQueueItemState.failed =>
                                tr(context, 'chat.replayable.failed'),
                            },
                            style: ZType.caption.copyWith(
                              color:
                                  items[i].state ==
                                      ReplayableQueueItemState.failed
                                  ? ZInk.dangerTone(context)
                                  : ZInk.muted(context),
                            ),
                          ),
                          if (items[i].state == ReplayableQueueItemState.failed &&
                              items[i].error != null)
                            Text(
                              items[i].error!,
                              style: ZType.caption.copyWith(
                                color: ZInk.muted(context),
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                        ],
                      ),
                    ),
                    if (items[i].state == ReplayableQueueItemState.failed)
                      _QueueAction(
                        icon: ZSymbols.refresh,
                        tooltip: tr(context, 'tasks.retry'),
                        onTap: () => queue.retry(items[i].commandId),
                      ),
                    _QueueAction(
                      icon: ZSymbols.close,
                      tooltip: tr(context, 'chat.replayable.undo'),
                      onTap: () => queue.cancel(items[i].commandId),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _PendingFilesBar extends StatelessWidget {
  final List<_PendingFile> files;
  final double? uploadProgress;
  final void Function(int index) onRemove;

  const _PendingFilesBar({
    required this.files,
    required this.uploadProgress,
    required this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(14, 4, 14, 0),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: ZInk.tile(context),
        borderRadius: BorderRadius.circular(ZRadius.tile),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (uploadProgress != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: LinearProgressIndicator(value: uploadProgress),
            ),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (var i = 0; i < files.length; i++)
                Chip(
                  avatar: const Icon(ZSymbols.attach_file, size: 14),
                  label: Text(
                    files[i].fileName,
                    style: ZType.caption,
                  ),
                  onDeleted: () => onRemove(i),
                  deleteIcon: const Icon(ZSymbols.close, size: 14),
                  visualDensity: VisualDensity.compact,
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// ---------------------------------------------------------------- interactions

/// One pending-interaction card — the shared builder for BOTH surfaces
/// (bottom strip and anchored-in-stream, D9) so resolve/snooze wiring stays
/// single-sourced. [readOnly] (design D2, subagent detail page) keeps the
/// question + options display while hiding every answering affordance.
/// [currentMode] is the session's collaboration mode, feeding the permission
/// card's full-access selector gate (R1 design 1.3).
Widget _interactionCardFor({
  required ConversationState state,
  required ConversationPort conversation,
  required Map<String, dynamic> interaction,
  required String currentMode,
  bool readOnly = false,
}) {
  final sessionId = state.snapshot?['sessionId'] as String? ?? '';
  // Keying by interactionId rebuilds the card's State when another
  // interaction takes its slot: the full-access mode, reply draft and hook
  // checklist stay with the card that owns them (official resets its card
  // state on requestId change).
  final key = interaction['interactionId'] is String
      ? ValueKey(interaction['interactionId'])
      : null;
  if ((interaction['payload'] as Map?)?['kind'] == 'workspaceHookReview') {
    final payload = interaction['payload'];
    return _HookReviewCard(
      key: key,
      interaction: interaction,
      readOnly: readOnly,
      onTrust: (reviewItemIds) => conversation.conversationCommands
          .respondWorkspaceHookReview(
            sessionId,
            payload is Map
                ? Map<String, dynamic>.from(payload)
                : const {},
            reviewItemIds,
          ),
    );
  }
  return _InteractionCard(
    key: key,
    interaction: interaction,
    readOnly: readOnly,
    currentMode: currentMode,
    onResolve: ({optionId, freeText, action, content}) =>
        conversation.conversationCommands.resolveInteraction(
          sessionId,
          interaction['interactionId'] as String? ?? '',
          optionId: optionId,
          freeText: freeText,
          action: action,
          content: content,
        ),
    onSnooze: () => conversation.conversationCommands.snoozeInteractionAutoResolution(
          sessionId,
          interaction['interactionId'] as String? ?? '',
        ),
  );
}

class _PendingInteractions extends StatelessWidget {
  final ConversationState state;
  final ConversationPort conversation;
  final String currentMode;

  const _PendingInteractions({
    required this.state,
    required this.conversation,
    required this.currentMode,
  });

  @override
  Widget build(BuildContext context) {
    final interactions = state.pendingInteractions;
    if (interactions.isEmpty) return const SizedBox.shrink();
    // D9 mutual exclusion: interactions whose anchorRowId resolved into the
    // held window render IN the stream (after their turn group) — the bottom
    // list carries only the unanchored rest.
    final anchoredIds =
        anchoredInteractionPlan(groupChatRows(state.rows), interactions)
            .anchoredIds;
    final bottom = [
      for (final interaction in interactions)
        if (!(interaction['interactionId'] is String &&
            anchoredIds.contains(interaction['interactionId'])))
        interaction,
    ];
    if (bottom.isEmpty) return const SizedBox.shrink();
    return Column(
      children: [
        for (final interaction in bottom)
          _interactionCardFor(
            state: state,
            conversation: conversation,
            interaction: interaction,
            currentMode: currentMode,
          ),
      ],
    );
  }
}

class _InteractionCard extends StatefulWidget {
  final Map<String, dynamic> interaction;
  final Future<dynamic> Function({
    String? optionId,
    String? freeText,
    String? action,
    Map<String, dynamic>? content,
  })
  onResolve;

  /// Defers the auto-resolution timer (web snoozeInteractionAutoResolution,
  /// desktop setting「提问自动继续」).
  final Future<void> Function()? onSnooze;

  /// Read-only boundary (design D2): question + options stay visible as
  /// plain display (option affordances greyed out); the answering inputs
  /// (free-text row, questions' custom answers + submit) and snooze hide —
  /// child-session questions are answered via the parent conversation.
  final bool readOnly;

  /// Session collaboration mode at render time (same source as the composer
  /// chip, `_modeValue`): the permission card's full-access row hides its
  /// selector when the session is already guarded or yolo (R1 design 1.3).
  final String currentMode;

  const _InteractionCard({
    super.key,
    required this.interaction,
    required this.onResolve,
    required this.currentMode,
    this.onSnooze,
    this.readOnly = false,
  });

  @override
  State<_InteractionCard> createState() => _InteractionCardState();
}

class _InteractionCardState extends State<_InteractionCard> {
  final _freeTextController = TextEditingController();
  bool _busy = false;

  /// Full-access row selector choice; `guarded` is the official default and
  /// only ever lives in this card's local state.
  String _fullAccessMode = 'guarded';

  /// One line-box metric for every permission-row text. [Wrap] has no
  /// baseline alignment; equal strut-forced line boxes plus centre alignment
  /// keep the label, description and rule-prefix baselines on one line.
  static final StrutStyle _permissionRowStrut = StrutStyle(
    fontFamily: ZType.sub.fontFamily,
    fontFamilyFallback: ZType.sub.fontFamilyFallback,
    fontSize: ZType.sub.fontSize,
    height: ZType.sub.height,
    forceStrutHeight: true,
  );

  @override
  void dispose() {
    _freeTextController.dispose();
    super.dispose();
  }

  Future<void> _resolve({
    String? optionId,
    String? freeText,
    String? action,
    Map<String, dynamic>? content,
  }) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.onResolve(
        optionId: optionId,
        freeText: freeText,
        action: action,
        content: content,
      );
    } catch (e) {
      debugPrint('[chat] resolveInteraction: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              e is CommandSuspendedException
                  ? tr(context, 'chat.suspend.pending')
                  : tr(context, 'chat.interact.submitFailed'),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Snooze is fire-and-forget on the sheet row: a suspension still owns a
  /// retry in the ledger, so surface the same notice the other operation
  /// commands use instead of letting the sentinel become an unhandled
  /// Future error.
  Future<void> _snooze() async {
    try {
      await widget.onSnooze!();
    } catch (e) {
      debugPrint('[chat] snoozeInteractionAutoResolution: $e');
      if (e is CommandSuspendedException && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr(context, 'chat.suspend.pending'))),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final payload = widget.interaction['payload'];
    if (payload is! Map) return const SizedBox.shrink();
    final kind = payload['kind'];
    final options = payload['options'];
    final questions = payload['questions'];
    final freeText = payload['freeText'] == true;
    // Sensitive input masking (D8): payload-level `sensitive` (F6 batch:
    // runtime @696465 — question-level has NO sensitive field) renders both
    // the free-text row and the questions' custom inputs in password mode.
    final sensitive = payload['sensitive'] == true;
    // A questions form replaces the free-text row —
    // each question carries its own custom-answer input, so a second input
    // would only blur which field answers what. The plain input stays for
    // freeText-only interactions (no questions): their only answering
    // channel.
    final hasQuestions = questions is List && questions.isNotEmpty;

    // Permission cards render a row list (design 1.4): every payload option
    // plus the full-access row, in official order. Other kinds keep the
    // Wrap-of-buttons path below.
    final permissionRows = kind == 'permission'
        ? permissionOptionRows(payload)
        : const <PermissionOptionRow>[];

    final title = kind == 'permission'
        ? trP(context, 'chat.interact.permission', [
            '${payload['toolName'] ?? ''}',
          ])
        : tr(context, 'chat.interact.waiting');

    return Container(
      margin: const EdgeInsets.fromLTRB(14, 4, 14, 0),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: ZColors.warning.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(ZRadius.tile),
        border: Border.all(color: ZColors.warning.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                ZSymbols.privacy_tip,
                size: 14,
                color: ZInk.warningTone(context),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title,
                  style: ZType.body.copyWith(color: ZInk.solid(context)),
                ),
              ),
            ],
          ),
          if (kind == 'userInput' &&
              (payload['prompt'] as String? ?? '').isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '${payload['prompt']}',
                style: ZType.sub.copyWith(color: ZInk.soft(context)),
              ),
            ),
          if (kind == 'permission' && payload['summary'] != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '${payload['summary']}',
                style: ZType.sub.copyWith(color: ZInk.soft(context)),
              ),
            ),
          const SizedBox(height: 8),
          if (kind == 'permission' && permissionRows.isNotEmpty)
            _permissionOptions(context, payload, permissionRows)
          else if (kind != 'permission' &&
              options is List &&
              options.isNotEmpty)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final option in options)
                  if (option is Map)
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        minimumSize: Size.zero,
                      ),
                      // Read-only (D2): options stay on display, greyed out.
                      onPressed: widget.readOnly || _busy
                          ? null
                          : () => _resolve(optionId: '${option['optionId']}'),
                      child: Text(
                        _optionLabel(option),
                        style: ZType.sub,
                      ),
                    ),
              ],
            ),
          if (questions is List && questions.isNotEmpty)
            _QuestionsView(
              questions: questions.cast<Map>(),
              busy: _busy,
              sensitive: sensitive,
              readOnly: widget.readOnly,
              onResolve: (content) =>
                  _resolve(content: content, action: 'accept'),
            ),
          if (freeText && !hasQuestions && !widget.readOnly)
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _freeTextController,
                    style: ZType.body,
                    obscureText: sensitive,
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: tr(context, 'chat.interact.hint'),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  icon: const Icon(ZSymbols.send, size: 18),
                  onPressed: _busy
                      ? null
                      : () =>
                            _resolve(freeText: _freeTextController.text.trim()),
                ),
              ],
            ),
          if (widget.onSnooze != null && !widget.readOnly)
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(top: 2),
                child: InkWell(
                  borderRadius: BorderRadius.circular(ZRadius.mini),
                  onTap: _busy ? null : _snooze,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 3,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          ZSymbols.snooze,
                          size: 12,
                          color: ZInk.muted(context),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          tr(context, 'chat.interact.snooze'),
                          style: ZType.caption.copyWith(
                            color: ZInk.muted(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // Permission cards: vertical option rows (design 1.4). The pure row model
  // comes from permission_options.dart; only the full-access selector state
  // lives here.
  Widget _permissionOptions(
    BuildContext context,
    Map payload,
    List<PermissionOptionRow> rows,
  ) {
    final selectorShown = fullAccessSelectorShown(
      modeSwitch: payload['modeSwitch'],
      currentMode: widget.currentMode,
    );
    final children = <Widget>[];
    for (final row in rows) {
      if (children.isNotEmpty) {
        children.add(const SizedBox(height: ZListRow.gap));
      }
      children.add(_permissionRow(context, row, selectorShown));
      if (row.isFullAccess) {
        children.add(
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 0),
            child: Row(
              children: [
                Icon(ZSymbols.info, size: 12, color: ZInk.muted(context)),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    tr(context, 'chat.interact.fullAccess.hint'),
                    style: ZType.caption.copyWith(color: ZInk.muted(context)),
                  ),
                ),
              ],
            ),
          ),
        );
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  Widget _permissionRow(
    BuildContext context,
    PermissionOptionRow row,
    bool selectorShown,
  ) {
    final enabled = !widget.readOnly && !_busy;
    final fullAccess = row.isFullAccess;
    final label = fullAccess
        ? (selectorShown
            ? tr(context, 'chat.interact.switchAction')
            : trP(context, 'chat.interact.allowAndSwitch', [
                tr(context, 'chat.mode.yolo'),
              ]))
        : (row.labelKey != null ? tr(context, row.labelKey!) : row.labelText);
    // The full-access row shows its label only (design 1.3); on other rows
    // rule prefixes replace the description (design 1.2 rule 6).
    final descriptionKey = fullAccess ? null : row.descriptionKey;
    final showPrefixes = !fullAccess && row.rulePrefixes.isNotEmpty;
    final labelText = Text(
      label,
      style: ZType.sub.copyWith(color: ZInk.solid(context)),
      strutStyle: _permissionRowStrut,
    );
    return InkWell(
      borderRadius: BorderRadius.circular(ZRadius.mini),
      onTap: enabled
          ? () => _resolve(
                optionId: fullAccess
                    ? fullAccessSubmitId(
                        selectorShown: selectorShown,
                        selectorChoice: _fullAccessMode,
                      )
                    : row.optionId,
              )
          : null,
      child: Padding(
        padding: ZListRow.padding,
        child: fullAccess
            ? Wrap(
                alignment: WrapAlignment.spaceBetween,
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  labelText,
                  if (selectorShown)
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        _permissionModeChip(context, 'guarded', enabled),
                        _permissionModeChip(context, 'yolo', enabled),
                      ],
                    ),
                ],
              )
            // Both row forms wrap: when the label runs out of room the
            // description / rule prefixes / mode chips move as a whole to
            // the next run instead of overflowing the row.
            : Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  labelText,
                  if (showPrefixes)
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        for (final prefix in row.rulePrefixes)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 0,
                            ),
                            decoration: BoxDecoration(
                              color: ZInk.inset(context),
                              borderRadius:
                                  BorderRadius.circular(ZRadius.mini),
                            ),
                            child: Text(
                              prefix,
                              style: ZType.caption.copyWith(
                                color: ZInk.solid(context),
                                fontFamily: 'monospace',
                              ),
                              strutStyle: _permissionRowStrut,
                            ),
                          ),
                      ],
                    )
                  else if (descriptionKey != null)
                    Text(
                      tr(context, descriptionKey),
                      style: ZType.caption.copyWith(
                        color: ZInk.muted(context),
                      ),
                      strutStyle: _permissionRowStrut,
                    ),
                ],
              ),
      ),
    );
  }

  Widget _permissionModeChip(
    BuildContext context,
    String mode,
    bool enabled,
  ) {
    final selected = _fullAccessMode == mode;
    return InkWell(
      borderRadius: BorderRadius.circular(ZRadius.pill),
      onTap: enabled ? () => setState(() => _fullAccessMode = mode) : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        decoration: BoxDecoration(
          color: selected
              ? ZInk.accentSoft(context, alpha: 0.1)
              : ZInk.inset(context),
          borderRadius: BorderRadius.circular(ZRadius.pill),
        ),
        child: Text(
          tr(context, 'chat.mode.$mode'),
          style: ZType.caption.copyWith(
            color: selected ? ZInk.accentText(context) : ZInk.soft(context),
          ),
        ),
      ),
    );
  }

  // Permission options ride the desktop lexicon's canonical English labels
  // ("chat.permission.*" family); when the schema-required `kind` ever goes
  // missing, these spellings still map to the localized strings. Model-
  // authored question choices (questions[].options) never pass through here
  // and render verbatim.
  static const _canonicalOptionLabels = {
    'allow once': 'chat.interact.allowOnce',
    'always allow': 'chat.interact.allowAlways',
    'always allow in this project': 'chat.interact.allowAlways',
    'deny': 'chat.interact.deny',
  };

  String _optionLabel(Map option) {
    // kind (schema-required enum) is the localization key; the wire `label`
    // is canonical English and would shadow it (10-28: zh UI showed English
    // buttons because label took precedence).
    final kind = option['kind'] as String?;
    final kindKey = switch (kind) {
      'allowOnce' => 'chat.interact.allowOnce',
      'allowAlways' => 'chat.interact.allowAlways',
      'deny' => 'chat.interact.deny',
      'custom' => 'chat.interact.custom',
      _ => null,
    };
    if (kindKey != null) return tr(context, kindKey);
    final label = option['label'] as String?;
    if (label != null && label.isNotEmpty) {
      final canonical = _canonicalOptionLabels[
          label.trim().toLowerCase()];
      return canonical == null ? label : tr(context, canonical);
    }
    return '${option['optionId'] ?? tr(context, 'chat.interact.pick')}';
  }
}

/// trustState values carried by the workspaceHookReview interaction items
/// (3.12.3 wire enum) with a badge color each. The colors below are base
/// (dark) references only — [_trustBadge] resolves every state through its
/// ZInk tone slot at the use site so the label stays readable in light mode;
/// the key set here must stay complete — the badge label lookup relies on
/// [containsKey].
const _hookTrustStates = <String, Color>{
  'not_applicable': ZColors.neutral500,
  'pending_trust': ZColors.warning,
  'trusted_persistent': ZColors.success,
  'blocked_untrusted': ZColors.danger,
  'blocked_policy': ZColors.danger,
  'revoked': ZColors.danger,
  'stale_digest': ZColors.warning,
};

/// Renders the `workspaceHookReview` interaction (3.12.3 workspace hooks):
/// workspace label, bundle summary and a per-hook checklist — every item
/// starts checked, so the single action trusts all pending hooks at once
/// (the desktop decision schema has no decline action; unanswered reviews
/// time out server-side).
class _HookReviewCard extends StatefulWidget {
  final Map<String, dynamic> interaction;
  final Future<dynamic> Function(List<String> reviewItemIds) onTrust;

  /// Read-only boundary (design D2, step-3 supplement): hides the trust
  /// action on the subagent detail page — respondWorkspaceHookReview is a
  /// write command against the child session.
  final bool readOnly;

  const _HookReviewCard({
    super.key,
    required this.interaction,
    required this.onTrust,
    this.readOnly = false,
  });

  @override
  State<_HookReviewCard> createState() => _HookReviewCardState();
}

class _HookReviewCardState extends State<_HookReviewCard> {
  final Set<String> _checked = {};
  bool _busy = false;

  /// Hook items of the interaction frame; tolerant of missing fields.
  List<Map> get _items {
    final payload = widget.interaction['payload'];
    final items = payload is Map ? payload['items'] : null;
    return items is List ? items.whereType<Map>().toList() : <Map>[];
  }

  @override
  void initState() {
    super.initState();
    _checked.addAll([for (final item in _items) '${item['reviewItemId']}']);
  }

  Future<void> _trust() async {
    if (_busy || _checked.isEmpty) return;
    setState(() => _busy = true);
    try {
      await widget.onTrust(List.of(_checked));
    } catch (e) {
      debugPrint('[chat] respondWorkspaceHookReview: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              e is CommandSuspendedException
                  ? tr(context, 'chat.suspend.pending')
                  : tr(context, 'chat.interact.submitFailed'),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final payload = widget.interaction['payload'];
    if (payload is! Map) return const SizedBox.shrink();
    final summary = payload['summary'];
    final summaryMap = summary is Map ? summary : const <String, dynamic>{};
    int count(String key) => (summaryMap[key] as num?)?.toInt() ?? 0;
    final workspaceLabel =
        '${payload['workspaceLabel'] ?? payload['workspaceIdentity'] ?? ''}';

    return Container(
      margin: const EdgeInsets.fromLTRB(14, 4, 14, 0),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: ZColors.warning.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(ZRadius.tile),
        border: Border.all(color: ZColors.warning.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                ZSymbols.fact_check,
                size: 14,
                color: ZInk.warningTone(context),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  workspaceLabel.isNotEmpty
                      ? workspaceLabel
                      : tr(context, 'chat.hook.title'),
                  style: ZType.body.copyWith(color: ZInk.solid(context)),
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              trP(context, 'chat.hook.summary', [
                '${count('eventCount')}',
                '${count('hookCount')}',
                '${count('pendingCount')}',
              ]),
              style: ZType.sub.copyWith(color: ZInk.soft(context)),
            ),
          ),
          for (final item in _items)
            _HookReviewItem(
              item: item,
              checked: _checked.contains('${item['reviewItemId']}'),
              busy: _busy,
              onChecked: widget.readOnly
                  ? null
                  : (on) => setState(() {
                        on == true
                            ? _checked.add('${item['reviewItemId']}')
                            : _checked.remove('${item['reviewItemId']}');
                      }),
            ),
          // Read-only: display-only card — no trust button (D2).
          if (!widget.readOnly)
            Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(top: 4),
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    minimumSize: Size.zero,
                  ),
                  onPressed: _busy || _checked.isEmpty ? null : _trust,
                child: Text(
                  tr(context, 'chat.hook.trustChecked'),
                  style: ZType.sub,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// One checklist row: hook name, event name, the command in mono small
/// print and a trustState badge.
class _HookReviewItem extends StatelessWidget {
  final Map item;
  final bool checked;
  final bool busy;

  /// Null on the read-only subagent detail page — the checkbox shows its
  /// state but cannot be toggled (D2).
  final ValueChanged<bool?>? onChecked;

  const _HookReviewItem({
    required this.item,
    required this.checked,
    required this.busy,
    this.onChecked,
  });

  @override
  Widget build(BuildContext context) {
    final displayName =
        '${item['displayName'] ?? item['reviewItemId'] ?? ''}';
    final event = '${item['event'] ?? ''}';
    final displayCommand = '${item['displayCommand'] ?? ''}';
    final trustState = '${item['trustState'] ?? ''}';
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 32,
          height: 28,
          child: Checkbox(value: checked, onChanged: busy ? null : onChecked),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        displayName,
                        style: ZType.sub.copyWith(
                          color: ZInk.solid(context),
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 6),
                    _trustBadge(context, trustState),
                  ],
                ),
                if (event.isNotEmpty)
                  Text(
                    event,
                    style: ZType.caption.copyWith(
                      color: ZInk.muted(context),
                    ),
                  ),
                if (displayCommand.isNotEmpty)
                  Text(
                    displayCommand,
                    style: ZType.caption.copyWith(
                      color: ZInk.faint(context),
                      fontFamily: 'monospace',
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _trustBadge(BuildContext context, String trustState) {
    if (trustState.isEmpty) return const SizedBox.shrink();
    final color = switch (trustState) {
      'blocked_untrusted' || 'blocked_policy' || 'revoked' =>
        ZInk.dangerTone(context),
      'pending_trust' || 'stale_digest' => ZInk.warningTone(context),
      'trusted_persistent' => ZInk.successTone(context),
      _ => _hookTrustStates[trustState] ?? ZColors.neutral500,
    };
    // Known enums render their localized label; unknown ones fall back to
    // the raw wire value instead of a broken tr key.
    final label = _hookTrustStates.containsKey(trustState)
        ? tr(context, 'chat.hook.state.$trustState')
        : trustState;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(ZRadius.mini),
      ),
      child: Text(label, style: ZType.caption.copyWith(color: color)),
    );
  }
}

/// Renders a form-style `userInput` interaction (the `questions` payload):
/// every question with its options. Selections stay local per question and
/// only the explicit ↑ submit sends the full-shape content
/// (`buildBotElicitationContent`: answers text keys + answer_N + accept).
class _QuestionsView extends StatefulWidget {
  final List<Map> questions;
  final bool busy;

  /// Payload-level `sensitive` (D8) — masks every question's custom input.
  final bool sensitive;

  /// Read-only boundary (design D2): option chips stay visible greyed out;
  /// the custom-answer chip/input and the submit button hide.
  final bool readOnly;
  final void Function(Map<String, dynamic> content) onResolve;

  const _QuestionsView({
    required this.questions,
    required this.busy,
    required this.sensitive,
    required this.onResolve,
    this.readOnly = false,
  });

  @override
  State<_QuestionsView> createState() => _QuestionsViewState();
}

class _QuestionsViewState extends State<_QuestionsView> {
  /// Collector — the semantic truth for option picks, custom-input open
  /// flags and custom text (see [InteractionAnswers]); the controllers
  /// below are view buffers only.
  InteractionAnswers _answers = const InteractionAnswers();

  /// One controller per question, created eagerly so the inline input can
  /// mount/unmount freely; a collapse always clears its text (no hidden
  /// state survives a collapse).
  final Map<int, TextEditingController> _customControllers = {};

  /// One focus node per question, paired with the controller. Focus is
  /// requested explicitly one frame after the input mounts — `autofocus`
  /// fires while the OEM IME (notably Xiaomi/HyperOS) is still starting and
  /// the show-keyboard request gets dropped.
  final Map<int, FocusNode> _customFocusNodes = {};

  @override
  void initState() {
    super.initState();
    for (var i = 0; i < widget.questions.length; i++) {
      final controller = TextEditingController();
      // Live rebuild while typing so the answered counter tracks the text.
      controller.addListener(() {
        if (mounted) setState(() {});
      });
      _customControllers[i] = controller;
      _customFocusNodes[i] = FocusNode();
    }
  }

  @override
  void dispose() {
    for (final controller in _customControllers.values) {
      controller.dispose();
    }
    for (final node in _customFocusNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  /// View-buffer half of a collapse: the collector already dropped the
  /// semantic text — controller.clear() never fires onChanged, so the
  /// buffer is dropped here and mirrored via [InteractionAnswers.setCustom].
  void _clearCustomView(int index) {
    if (_customControllers[index]!.text.isNotEmpty) {
      _customControllers[index]!.clear();
      _answers = _answers.setCustom(index, '');
    }
  }

  /// Unified toggle: tapping the picked option deselects it (single-select
  /// may return to "nothing picked"), tapping another single-select option
  /// re-chooses. Any option tap collapses the custom input and drops its
  /// text — single-select options and the custom answer are mutually
  /// exclusive.
  void _toggleOption(int index, Map question, String value) {
    setState(() {
      _answers = _answers.toggleOption(index, question, value);
      _clearCustomView(index);
    });
  }

  /// Custom chip: expands the inline input and focuses it on the next frame
  /// (see [_customFocusNodes] for why not `autofocus`); tapping again
  /// collapses and clears. Multi-select keeps custom as an extra coexisting
  /// answer; single-select clears the picked option first.
  void _toggleCustom(int index, Map question) {
    setState(() {
      final wasOpen = _answers.customOpen.contains(index);
      _answers = _answers.toggleCustom(index, question);
      if (wasOpen) _clearCustomView(index);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _answers.customOpen.contains(index)) {
        _customFocusNodes[index]?.requestFocus();
      }
    });
  }

  /// Wire shape assembly lives in [buildInteractionContent]; this only
  /// pairs the current questions with the collector.
  Map<String, dynamic> _buildContent() =>
      buildInteractionContent(widget.questions, _answers);

  @override
  Widget build(BuildContext context) {
    final answered = [
      for (var i = 0; i < widget.questions.length; i++)
        if (_answers.answersOf(i).isNotEmpty) i,
    ].length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < widget.questions.length; i++)
          _QuestionItem(
            index: i,
            question: widget.questions[i],
            busy: widget.busy,
            sensitive: widget.sensitive,
            readOnly: widget.readOnly,
            selected: _answers.selections[i] ?? const [],
            customOpen: _answers.customOpen.contains(i),
            customController: _customControllers[i]!,
            customFocusNode: _customFocusNodes[i]!,
            onToggleOption: (value) =>
                _toggleOption(i, widget.questions[i], value),
            onToggleCustom: () => _toggleCustom(i, widget.questions[i]),
            onCustomChanged: (text) => _answers = _answers.setCustom(i, text),
          ),
        // Read-only (D2): no answering → no submit row (the answered
        // counter inside it can never light up either).
        if (!widget.readOnly)
          Align(
          alignment: Alignment.centerRight,
          child: Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Answered counter, only once something is answered.
                if (answered > 0)
                  Padding(
                    padding: const EdgeInsets.only(right: 9),
                    child: Text(
                      trP(context, 'chat.interact.answered', [
                        '$answered',
                        '${widget.questions.length}',
                      ]),
                      style: ZType.caption.copyWith(
                        color: ZInk.faint(context),
                      ),
                    ),
                  ),
                // ↑ submit: the composer send key's squircle, bottom-right of
                // the card like the composer. Always tappable — nothing
                // picked sends the explicit "no answer" content; busy is the
                // one disabled/spinner state.
                SizedBox(
                  width: 36,
                  height: 36,
                  child: Tooltip(
                    message: tr(context, 'chat.interact.submitAnswers'),
                    child: Material(
                      color: widget.busy
                          ? ZInk.accentSoft(context, alpha: 0.75)
                          : ZInk.accent(context),
                      borderRadius: BorderRadius.circular(ZRadius.mini),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(ZRadius.mini),
                        onTap: widget.busy
                            ? null
                            : () => widget.onResolve(_buildContent()),
                        child: Center(
                          child: widget.busy
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(
                                  ZSymbols.arrow_upward,
                                  size: 18,
                                  color: Colors.white,
                                ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _QuestionItem extends StatelessWidget {
  final int index;
  final Map question;
  final bool busy;

  /// Payload-level `sensitive` (D8) — password-mode custom input.
  final bool sensitive;

  /// Read-only boundary (design D2): option chips grey out; the custom
  /// -answer chip and its input never render.
  final bool readOnly;
  final List<String> selected;
  final bool customOpen;
  final TextEditingController customController;
  final FocusNode customFocusNode;
  final void Function(String value) onToggleOption;
  final void Function() onToggleCustom;

  /// Single sync point from the view buffer into the collector — the
  /// controller stays the view truth, [InteractionAnswers] the semantic one
  /// (the live rebuild for the answered counter rides the controller's
  /// addListener above).
  final void Function(String text) onCustomChanged;

  const _QuestionItem({
    required this.index,
    required this.question,
    required this.busy,
    required this.sensitive,
    required this.readOnly,
    required this.selected,
    required this.customOpen,
    required this.customController,
    required this.customFocusNode,
    required this.onToggleOption,
    required this.onToggleCustom,
    required this.onCustomChanged,
  });

  @override
  Widget build(BuildContext context) {
    final q = question;
    final label = q['label'] ?? q['question'] ?? q['value'] ?? '';
    final options = q['options'];
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${index + 1}. $label',
            style: ZType.sub.copyWith(height: 1.4, color: ZInk.solid(context)),
          ),
          if (q['description'] != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                '${q['description']}',
                style: ZType.caption.copyWith(color: ZInk.faint(context)),
              ),
            ),
          if (options is List && options.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final o in options)
                    if (o is Map)
                      FilterChip(
                        label: Text(
                          '${o['label'] ?? o['value'] ?? ''}',
                          style: ZType.sub,
                        ),
                        selected: selected.contains('${o['value']}'),
                        // Read-only (D2): the option stays on display,
                        // greyed out.
                        onSelected: busy || readOnly
                            ? null
                            : (on) => onToggleOption('${o['value']}'),
                      ),
                  // Read-only (D2): the custom answer opens an input — an
                  // answering affordance, hidden.
                  if (!readOnly)
                    FilterChip(
                      avatar: const Icon(ZSymbols.edit, size: 13),
                      label: Text(
                        tr(context, 'chat.interact.customAnswer'),
                        style: ZType.sub,
                      ),
                      selected: customOpen,
                      onSelected: busy ? null : (on) => onToggleCustom(),
                    ),
                ],
              ),
            ),
            if (customOpen && !readOnly)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: TextField(
                  key: ValueKey('askq-custom-$index'),
                  controller: customController,
                  focusNode: customFocusNode,
                  enabled: !busy,
                  onChanged: onCustomChanged,
                  obscureText: sensitive,
                  style: ZType.sub,
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: tr(context, 'chat.interact.customHint'),
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// ---------------------------------------------------------------- sheets

/// 'builtin:zai-coding-plan/GLM-5.2' → (provider, model)
/// 'uuid/deepseek/deepseek-v4.1-flash' → (uuid, 'deepseek/deepseek-v4.1-flash')
/// Split on the FIRST slash, mirroring the desktop `FC` parse: the provider
/// is the leading segment and the model is everything after it — model ids
/// may themselves contain '/' (Command Code's deepseek family), so a
/// trailing-slash split would put part of the model into the provider.
(String, String) _splitModelValue(String value) {
  final idx = value.indexOf('/');
  if (idx <= 0) return (value, value);
  return (value.substring(0, idx), value.substring(idx + 1));
}

/// The `provider/model` composite of the model the composer and the config
/// sheet treat as current (design 11-09 §2) — both consumers need it and
/// neither State reaches the other, so it lives at top level.
///
/// The three original conditions are preserved verbatim: a live session with
/// a non-empty `config['model']` answers the composite; a draft (or a live
/// session whose config has not landed) answers the draft pick, else the
/// prep's model currentValue. [isDraft] is the caller's notion — the composer
/// keys off `sessionId == null`, the sheet off null OR empty.
String currentModelValueOf({
  required bool isDraft,
  required Map<String, dynamic>? config,
  required Map<String, String>? draftConfig,
  required WorkspacePrep? prep,
}) {
  final liveModel = config?['model'];
  if (!isDraft && liveModel != null && '$liveModel'.isNotEmpty) {
    return '${config?['provider'] ?? ''}/$liveModel';
  }
  return draftConfig?['model'] ?? '${prep?.option('model')?.currentValue ?? ''}';
}

/// Thought-level chain for [currentModelValue] (design 11-09 §2):
///
/// 1. the model option's own `modelThoughtLevels` — per-model, correct right
///    after a switch without re-fetching prep;
/// 2. the prep `thought_level` options — the current model's levels at fetch
///    time, and the sheet's pre-11-09 source;
/// 3. the session config snapshot's `thoughtLevels` — the pre-existing last
///    resort.
///
/// Level 1 and 2 agree until a switch (same prep response), so 1 > 2 is safe.
List<String> thoughtChoicesOf({
  required WorkspacePrep? prep,
  required String currentModelValue,
  required List<String> configLevels,
}) {
  final levels = modelOptionOf(prep, currentModelValue)?.modelThoughtLevels;
  if (levels != null && levels.isNotEmpty) return levels;
  final fromPrep =
      prep?.option('thought_level')?.options.map((o) => o.value).toList() ??
      const <String>[];
  return fromPrep.isNotEmpty ? fromPrep : configLevels;
}

/// Hides model choices whose `account:*` provider group the account is not
/// entitled to (design 10-24 §3). [entitledIds] null = the provider-settings
/// view could not be read (old desktop / bridge failure) → no filtering,
/// everything renders as before. An empty set is a successful read with zero
/// entitlements and filters every unentitled account group.
///
/// [currentProviderId] is exempt: the group holding the model in use (live
/// config or draft pick) never hides — a selection vanishing from the list
/// is more confusing than a visible unusable group. Personal providers
/// (non-`account:` ids) and options without a provider id are never hidden.
List<ConfigOptionValue> filterByEntitlement(
  List<ConfigOptionValue> choices, {
  required Set<String>? entitledIds,
  required String? currentProviderId,
}) {
  final entitled = entitledIds;
  if (entitled == null) return choices;
  return [
    for (final choice in choices)
      if (!_hidesModelChoice(choice, entitled, currentProviderId)) choice,
  ];
}

bool _hidesModelChoice(
  ConfigOptionValue choice,
  Set<String> entitledIds,
  String? currentProviderId,
) {
  final id = choice.modelProviderId;
  return id != null &&
      id.startsWith('account:') &&
      !entitledIds.contains(id) &&
      id != currentProviderId;
}

/// Why [StartPlanAutoSwitch.evaluate] considers the current Start plan done.
enum StartPlanSwitchReason { exhausted, expired, disentitled }

/// The auto-switch decision: which prep model option to switch to and which
/// terminal signal fired (design 10-24 §2).
typedef StartPlanSwitchPlan = ({
  ConfigOptionValue targetOption,
  StartPlanSwitchReason reason,
});

/// Start-plan terminal detection and target selection (design 10-24 §2) —
/// a pure function over the already-loaded page state, unit-tested against
/// the live-probed snapshot shapes (research §3/§7).
class StartPlanAutoSwitch {
  static final RegExp _startPlanProvider =
      RegExp(r'^account:(zai|bigmodel)-start-plan$');
  static final RegExp _codingPlanProvider =
      RegExp(r'^account:(zai|bigmodel)-(individual|team)-coding-plan$');

  /// Returns the switch plan when the live session's provider is a Start
  /// plan AND one of the three terminal signals fired AND an entitled
  /// coding-plan option exists; null otherwise (nothing to do, or not this
  /// feature's business).
  ///
  /// [entitledIds] follows the gateway convention: null = the provider
  /// settings view could not be read, so entitlement is unknown and the
  /// whole judgement is skipped; an empty set still judges (the target
  /// lookup then simply finds nothing).
  static StartPlanSwitchPlan? evaluate({
    required EntitlementView view,
    required Set<String>? entitledIds,
    required String? currentProviderId,
    required String? currentModelId,
    required List<ConfigOptionValue> modelOptions,
  }) {
    final provider = currentProviderId ?? '';
    if (!_startPlanProvider.hasMatch(provider)) return null;
    if (entitledIds == null) return null;
    final reason = view.exhausted
        ? StartPlanSwitchReason.exhausted
        : view.data?['startPlanExpired'] == true
        ? StartPlanSwitchReason.expired
        : !entitledIds.contains(provider)
        ? StartPlanSwitchReason.disentitled
        : null;
    if (reason == null) return null;
    // Official FPe order: an entitled coding plan (individual/team) outranks
    // the Start plan; the set preserves the provider-settings view order.
    String? targetProvider;
    for (final id in entitledIds) {
      if (_codingPlanProvider.hasMatch(id)) {
        targetProvider = id;
        break;
      }
    }
    if (targetProvider == null) return null;
    final candidates = [
      for (final option in modelOptions)
        if (_optionProviderId(option) == targetProvider) option,
    ];
    if (candidates.isEmpty) return null;
    final modelId = _splitModelValue(currentModelId ?? '').$2;
    final target = modelId.isEmpty
        ? candidates.first
        : candidates.firstWhere(
            (option) => _splitModelValue(option.value).$2 == modelId,
            orElse: () => candidates.first,
          );
    return (targetOption: target, reason: reason);
  }

  /// The option's provider: the wire `modelProviderId` when present, else
  /// the provider segment of its `provider/model` value (older desktops).
  static String? _optionProviderId(ConfigOptionValue option) {
    final explicit = option.modelProviderId;
    if (explicit != null && explicit.isNotEmpty) return explicit;
    final fromValue = _splitModelValue(option.value).$1;
    return fromValue.isEmpty ? null : fromValue;
  }
}

class _ModelModeSheet extends StatelessWidget {
  final ConversationPort conversation;
  final ConversationState? state;
  final WorkspacePrep? prep;
  final String? sessionId;

  /// PRD 09-19 fallback: enabled providers from the `model-provider`
  /// channel, fetched by the page only when [prep] carries no model
  /// options. Empty when the channel is gone → the degraded text stays.
  final List<Map<String, dynamic>> providerCatalog;
  final Map<String, String>? draftConfig;
  final void Function(String key, String value)? onDraftChange;

  /// Entitled `account:*` provider ids prefetched by the page (design
  /// 10-24 §3) — null keeps every group (view unreachable / no answer).
  final Set<String>? entitledIds;

  /// Provider of the currently selected model (live config or draft pick);
  /// its group is exempt from the entitlement filter.
  final String? currentProviderId;

  /// Design 10-01: every issued switchModelConfig is reported to the page
  /// (which stores it as [_ChatPageState._lastSwitch]) so a bridge-lost
  /// switch can be auto-retried once on revert detection.
  final void Function(_LastSwitch record)? onSwitchIssued;

  /// Live-session model tap (design 10-24 §4): the whole switch chain lives
  /// in [_ChatPageState.switchModel] so the Start-plan auto switch reuses it
  /// verbatim; the sheet only forwards the choice.
  final void Function(ConfigOptionValue value)? onSwitchModel;

  const _ModelModeSheet({
    required this.conversation,
    required this.state,
    required this.prep,
    required this.sessionId,
    required this.providerCatalog,
    this.draftConfig,
    this.onDraftChange,
    this.entitledIds,
    this.currentProviderId,
    this.onSwitchIssued,
    this.onSwitchModel,
  });

  bool get _isDraft => sessionId == null || sessionId!.isEmpty;

  /// Config options beyond the model/mode/thought selects (e.g. max output
  /// length, search enhancement) surfaced read-only from prepareWorkspace.
  List<ConfigOption> get _otherOptions {
    const known = {'model', 'mode', 'thought_level'};
    final options = prep?.configOptions;
    if (options == null) return const [];
    return options.where((o) => !known.contains(o.id)).toList();
  }

  @override
  Widget build(BuildContext context) {
    // Session availability (task 11-24 R3) rides live state notifications:
    // the sheet is stateless and opened imperatively, so wrapping the body
    // keeps an OPEN sheet's chip gating in step with availability flips.
    final state = this.state;
    if (state == null) return _buildBody(context);
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) => _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final sid = sessionId ?? '';
    final config = state?.config ?? const {};
    final modelOption = prep?.option('model');
    // PRD 09-19: when prepareWorkspace ships no usable model options, the
    // model section renders the model-provider catalog instead; provider
    // ids never contain '/', so `_splitModelValue` still splits cleanly.
    // Design 10-24 §3: the entitlement filter runs once over the assembled
    // list (wire options and the fallback catalog alike) before rendering.
    final modelChoices = filterByEntitlement(
      (modelOption != null && modelOption.options.isNotEmpty)
          ? modelOption.options
          : <ConfigOptionValue>[
              for (final p in providerCatalog)
                for (final m in (p['models'] as List? ?? const []))
                  ConfigOptionValue(
                    value:
                        '${p['id'] ?? p['name'] ?? ''}/'
                        '${m is Map ? '${m['id'] ?? m['modelId'] ?? ''}' : '$m'}',
                    name: m is Map ? '${m['id'] ?? m['modelId'] ?? ''}' : '$m',
                    // Same provider segment the value carries; missing ids
                    // stay null (never filtered — nothing to match on).
                    modelProviderId: p['id'] is String &&
                            (p['id'] as String).isNotEmpty
                        ? p['id'] as String
                        : null,
                    modelProviderName: '${p['name'] ?? p['id'] ?? ''}',
                  ),
            ],
      entitledIds: entitledIds,
      currentProviderId: currentProviderId,
    );
    final modeOption = prep?.option('mode');
    final thoughtOption = prep?.option('thought_level');
    final followup = '${config['followupMode'] ?? 'queue'}';
    // Session availability (task 11-24 R3): the sheet is rebuilt from the
    // live state on every notify, so these read directly.
    final switchAllowed = state?.isActionAllowed('switchModelConfig') ?? true;
    final followupAllowed = state?.isActionAllowed('setFollowupMode') ?? true;

    // Current selection: prefer the LIVE session config (updates after a
    // switch), fall back to prepareWorkspace's currentValue / draft. The
    // draft branch walks the same chain the payload ships
    // ([effectiveNewTaskThought]) so the sheet never shows "unselected"
    // while createSession carries a defaulted level.
    final currentModelValue = currentModelValueOf(
      isDraft: _isDraft,
      config: config,
      draftConfig: draftConfig,
      prep: prep,
    );
    // The selected model's own thought table (design 11-09 §4/§5) — the
    // draft branch and the chip list both read it so the displayed pick and
    // the createSession default never disagree with the rendered list.
    final targetOption = modelOptionOf(prep, currentModelValue);
    final thoughtChoices = thoughtChoicesOf(
      prep: prep,
      currentModelValue: currentModelValue,
      configLevels: state?.thoughtLevels ?? const [],
    );
    final currentThoughtValue = _isDraft
        ? effectiveNewTaskThought(
            draftConfig,
            prep,
            targetLevels: targetOption?.modelThoughtLevels,
            targetDefault: targetOption?.modelDefaultThoughtLevel,
          )
        : (state?.currentThought.isNotEmpty == true
              ? state!.currentThought
              : '${thoughtOption?.currentValue ?? ''}');
    final currentModeValue = _isDraft
        ? (draftConfig?['mode'] ?? 'build')
        : state?.currentMode ?? 'build';

    return zSheetScaffold(
      context,
      child: Padding(
        padding: const EdgeInsets.symmetric(
            horizontal: ZSpacing.screen, vertical: 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _isDraft
                  ? tr(context, 'chat.sheet.draftTitle')
                  : tr(context, 'chat.sheet.title'),
              style: ZType.heading,
            ),
            const SizedBox(height: 16),
            if (modelChoices.isNotEmpty) ...[
              // Desktop ships config-option names in English (wire 3.14 定证
              // `{id:"model", name:"Model"}` — same class as "Full access",
              // i18n spec §9), so the section header always rides the local
              // lexicon; `option('model')` matches by id, so there is no
              // other legit desktop name to fall back to.
              Text(
                tr(context, 'chat.composer.modelPlaceholder'),
                style: ZType.body.copyWith(color: ZInk.solid(context)),
              ),
              const SizedBox(height: 8),
              // The menu groups models by provider (BigModel /
              // tx / kimi_zz …): header whenever the provider changes.
              // The GROUP KEY prefers the provider id (design 10-24 §4) so
              // two providers sharing a display name never merge; the header
              // text stays the provider name.
              for (final (i, v) in modelChoices.indexed) ...[
                if (i == 0 ||
                    (v.modelProviderId ?? v.modelProviderName) !=
                        (modelChoices[i - 1].modelProviderId ??
                            modelChoices[i - 1].modelProviderName))
                  Padding(
                    padding: EdgeInsets.only(top: i == 0 ? 0 : 10, bottom: 2),
                    child: Text(
                      v.modelProviderName ?? v.name,
                      style: ZType.caption.copyWith(
                        fontWeight: FontWeight.w600,
                        color: ZInk.ghost(context),
                      ),
                    ),
                  ),
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    currentModelValue == v.value
                        ? ZSymbols.radio_button_checked
                        : ZSymbols.radio_button_unchecked,
                    size: 18,
                    color: currentModelValue == v.value
                        ? ZInk.accent(context)
                        : ZInk.ghost(context),
                  ),
                  title: Text(
                    v.name,
                    style: ZType.body.copyWith(color: ZInk.solid(context)),
                  ),
                  subtitle: v.modelProviderName != null
                      ? Text(
                          v.modelProviderName!,
                          style: ZType.caption.copyWith(
                            color: ZInk.faint(context),
                          ),
                        )
                      : null,
                  onTap: () {
                    if (_isDraft) {
                      onDraftChange?.call('model', v.value);
                    } else if (switchAllowed) {
                      // Behavior frozen (design 10-24 §4): the page method is
                      // the very chain that used to live here — thought
                      // validity, optimistic patch, revert trace, retry
                      // record and the sheet-close choreography.
                      onSwitchModel?.call(v);
                    }
                  },
                  // availability.switchModelConfig (task 11-24 R3).
                  enabled: _isDraft || switchAllowed,
                ),
              ],
              const SizedBox(height: 12),
            ] else
              Text(
                trP(context, 'chat.sheet.currentModel', [
                  state?.currentModel ?? '',
                ]),
                style: ZType.sub.copyWith(color: ZInk.muted(context)),
              ),
            if (thoughtChoices.isNotEmpty) ...[
              // Same wire discipline as the model header above: desktop
              // config-option names are English ("Thought level"), the
              // section title always rides the local lexicon (the chip
              // labels below stay the desktop originals).
              Text(
                tr(context, 'chat.sheet.thought'),
                style: ZType.body.copyWith(color: ZInk.solid(context)),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                children: [
                  for (final value in thoughtChoices)
                    ChoiceChip(
                      label: Text(thoughtLevelLabel(prep, value)),
                      selected:
                          currentThoughtValue == value ||
                          state?.currentThought == value,
                      // availability.switchModelConfig (task 11-24 R3): the
                      // thought pick issues the same command; drafts stay
                      // editable (nothing is sent from a draft).
                      onSelected: _isDraft || switchAllowed
                          ? (_) {
                        if (_isDraft) {
                          onDraftChange?.call('thought', value);
                        } else {
                          final modelValue = currentModelValue;
                          final (provider, model) = modelValue.isNotEmpty
                              ? _splitModelValue(modelValue)
                              : (
                                  '${config['provider'] ?? ''}',
                                  '${config['model'] ?? ''}',
                                );
                          Map<String, dynamic> switchedConfig() => {
                            ...?state!.config,
                            'thought': value,
                          };
                          void patch() => state?.optimisticPatch({
                            'config': switchedConfig(),
                          });
                          onSwitchIssued?.call(
                            _LastSwitch(sid, provider, model, value, patch),
                          );
                          _apply(
                            context,
                            () => conversation.conversationCommands.switchModelConfig(
                              sid,
                              provider: provider,
                              model: model,
                              thought: value,
                            ),
                            // Same trace discipline as the model switch
                            // (design 10-02 Step 3): accepted clears, lost
                            // ack lands the patch and arms.
                            onAccepted: () {
                              state?.clearConfigRevertTrace();
                              patch();
                            },
                            onTimeoutOptimistic: () {
                              patch();
                              state?.armConfigRevertTrace({
                                'config': switchedConfig(),
                              });
                            },
                          );
                        }
                      }
                          : null,
                    ),
                ],
              ),
            ] else if ((state?.thoughtLevels ?? const []).isNotEmpty) ...[
              Text(
                tr(context, 'chat.sheet.thought'),
                style: ZType.body.copyWith(color: ZInk.solid(context)),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                children: [
                  for (final level in state!.thoughtLevels)
                    ChoiceChip(
                      label: Text(level),
                      selected: state?.currentThought == level,
                      // availability.switchModelConfig (task 11-24 R3).
                      onSelected: switchAllowed
                          ? (_) {
                        // The degraded path never patched optimistically, so
                        // the record's re-land is a no-op — the retry only
                        // re-sends the command (behavior frozen otherwise).
                        onSwitchIssued?.call(
                          _LastSwitch(
                            sid,
                            '${config['provider'] ?? ''}',
                            '${config['model'] ?? ''}',
                            level,
                            () {},
                          ),
                        );
                        _apply(
                          context,
                          () => conversation.conversationCommands.switchModelConfig(
                            sid,
                            provider: '${config['provider'] ?? ''}',
                            model: '${config['model'] ?? ''}',
                            thought: level,
                          ),
                        );
                      }
                          : null,
                    ),
                ],
              ),
            ],
            const SizedBox(height: 16),
            Text(
              tr(context, 'chat.sheet.mode'),
              style: ZType.body.copyWith(color: ZInk.solid(context)),
            ),
            const SizedBox(height: 8),
            if (modeOption != null && modeOption.options.isNotEmpty)
              for (final v in modeOption.options)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    currentModeValue == v.value
                        ? ZSymbols.radio_button_checked
                        : ZSymbols.radio_button_unchecked,
                    size: 18,
                    color: currentModeValue == v.value
                        ? ZInk.accent(context)
                        : ZInk.ghost(context),
                  ),
                  // Desktop's config-options payload carries English-only
                  // names ("Full access" for yolo); local labels are the
                  // display source, same table the no-prep fallback uses.
                  title: Text(
                    tr(context, 'chat.mode.${v.value}'),
                    style: ZType.body.copyWith(color: ZInk.solid(context)),
                  ),
                  subtitle: Text(
                    tr(context, 'chat.mode.${v.value}.desc'),
                    style: ZType.caption.copyWith(
                      color: ZInk.faint(context),
                    ),
                  ),
                  onTap: () {
                    if (_isDraft) {
                      onDraftChange?.call('mode', v.value);
                    } else {
                      _apply(
                        context,
                        () => conversation.conversationCommands.switchCollaborationMode(sid, v.value),
                        onAccepted: () => state?.optimisticPatch({
                          'config': {...?state!.config, 'mode': v.value},
                        }),
                      );
                    }
                  },
                )
            else
              for (final m in const ['build', 'edit', 'plan', 'yolo'])
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    currentModeValue == m
                        ? ZSymbols.radio_button_checked
                        : ZSymbols.radio_button_unchecked,
                    size: 18,
                    color: currentModeValue == m
                        ? ZInk.accent(context)
                        : ZInk.ghost(context),
                  ),
                  title: Text(
                    tr(context, 'chat.mode.$m'),
                    style: ZType.body.copyWith(color: ZInk.solid(context)),
                  ),
                  subtitle: Text(
                    tr(context, 'chat.mode.$m.desc'),
                    style: ZType.caption.copyWith(color: ZInk.faint(context)),
                  ),
                  onTap: () {
                    if (_isDraft) {
                      onDraftChange?.call('mode', m);
                    } else {
                      _apply(
                        context,
                        () => conversation.conversationCommands.switchCollaborationMode(sid, m),
                        onAccepted: () => state?.optimisticPatch({
                          'config': {...?state!.config, 'mode': m},
                        }),
                      );
                    }
                  },
                ),
            if (!_isDraft) ...[
              const SizedBox(height: 16),
              Text(
                tr(context, 'chat.sheet.followup'),
                style: ZType.body.copyWith(color: ZInk.solid(context)),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                children: [
                  for (final f in const ['queue', 'guide'])
                    ChoiceChip(
                      label: Text(
                        f == 'queue'
                            ? tr(context, 'chat.followup.queue')
                            : tr(context, 'chat.followup.guide'),
                      ),
                      selected: followup == f,
                      onSelected: followupAllowed
                          ? (_) => _apply(
                              context,
                              () => conversation.conversationCommands
                                  .setFollowupMode(sid, f),
                              onAccepted: () => state?.optimisticPatch({
                                'config': {
                                  ...?state!.config,
                                  'followupMode': f,
                                },
                              }),
                            )
                          : null,
                    ),
                ],
              ),
            ],
            if (_otherOptions.isNotEmpty) ...[
              const SizedBox(height: 16),
              Text(
                tr(context, 'chat.sheet.other'),
                style: ZType.body.copyWith(color: ZInk.solid(context)),
              ),
              const SizedBox(height: 8),
              for (final o in _otherOptions)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Text(
                          o.name,
                          style: ZType.body.copyWith(color: ZInk.solid(context)),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '${o.currentValue}',
                        style: ZType.sub.copyWith(color: ZInk.muted(context)),
                      ),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Runs a config command and lands [onAccepted] on an accepted answer.
///
/// [onTimeoutOptimistic] marks a switchModelConfig call (PRD 09-19): the
/// server answers `accepted` but pushes no confirming frame, and the
/// bridge's ~10s reconnect window can swallow the response after the
/// server already applied the switch. A transport-level failure is
/// therefore not a rejection: the callback lands the optimistic patch,
/// the sheet closes with a "pending" toast, and the next sheet open (or
/// a later state frame) shows the real value. Explicit status
/// rejections keep the rejection SnackBar and never patch.
///
/// Design 10-02 Step 3: the same switch calls also confirm an ACCEPTED
/// switch with the pending-semantics toast — the desktop applies the
/// switch lazily (it lands on the user's next message), so the sheet
/// close alone reads as "nothing happened".
///
/// [closeSheet] is the sheet choreography (pop + pending toast): true for
/// every config-sheet control; false for the Start-plan auto switch, which
/// runs on the page's context outside any sheet and reports with its own
/// toast (design 10-24 §4). The rejection SnackBar and the lost-ack patch
/// are identical either way. Returns whether the command was accepted or
/// optimistically applied (lost ack = pending), false on explicit
/// rejection or an unrelated failure.
Future<bool> _apply(
  BuildContext context,
  Future<dynamic> Function() run, {
  void Function()? onAccepted,
  void Function()? onTimeoutOptimistic,
  bool closeSheet = true,
}) async {
  try {
    final res = await run();
    if (context.mounted) {
      if (res is Map &&
          res['status'] != null &&
          res['status'] != 'accepted') {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              trP(context, 'chat.sheet.rejected', [
                '${res['reasonCode'] ?? res['status']}',
              ]),
            ),
          ),
        );
        return false;
      }
      onAccepted?.call();
      if (closeSheet) Navigator.pop(context);
      if (onTimeoutOptimistic != null && closeSheet) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr(context, 'chat.sheet.switchPending'))),
        );
      }
      return true;
    }
  } catch (e) {
    debugPrint('[chat] sheet op: $e');
    if (onTimeoutOptimistic != null && context.mounted) {
      onTimeoutOptimistic();
      if (closeSheet) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr(context, 'chat.sheet.switchPending'))),
        );
      }
      return true;
    } else if (context.mounted) {
      // switchModelConfig keeps the §12 path above (onTimeoutOptimistic);
      // every other config command gets the suspension notice, never the
      // raw sentinel text.
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            e is CommandSuspendedException
                ? tr(context, 'chat.suspend.pending')
                : trP(context, 'chat.op.failed', [
                    commandErrorCopy('$e', localeOf(context)) ?? '$e',
                  ]),
          ),
        ),
      );
    }
  }
  return false;
}

/// Context usage detail panel, restyled onto the desktop/remote entitlement
/// panel (PRD internal-task, pixel spec in
/// research/reference-panel-spec.md): capacity head, six-class legend,
/// cache hit rate, remaining quota block, and the bottom limit columns.
class _UsageSheet extends StatelessWidget {
  final ConversationState state;

  /// Entitlement snapshot taken when the sheet opened (R7) — the limit
  /// columns and the reset countdown read it; no polling inside the sheet.
  final EntitlementView? entitlement;
  final QuotaResetController controller;

  /// Opens the reset dialog with the pools this sheet found resettable.
  final void Function(Set<String>) onUseReset;

  const _UsageSheet({
    required this.state,
    required this.entitlement,
    required this.controller,
    required this.onUseReset,
  });

  @override
  Widget build(BuildContext context) {
    // Live refresh (acceptance 4): usage_update events notify the state
    // while the sheet is open, so read the numbers inside a listener.
    return SafeArea(
      child: ListenableBuilder(
        listenable: state,
        builder: (context, _) {
          final contextUsage = state.contextUsage;
          return ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.85,
            ),
            child: SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                    ZSpacing.screen, 4, ZSpacing.screen, 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (contextUsage.hasData)
                      _contextSection(context, contextUsage),
                    if (contextUsage.breakdown.isNotEmpty)
                      _legend(context, contextUsage.breakdown),
                    if (contextUsage.hitRate != null)
                      _hitRateRow(context, contextUsage.hitRate!),
                    _remainingSection(context),
                    _limitsColumns(context),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// R1 — capacity head: label + used/max/pct on the right, gradient bar
  /// below (`bg-surface` track; orange above the >0.8 threshold).
  Widget _contextSection(BuildContext context, ContextUsageView view) {
    final ratio = view.ratio ?? 0.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Flexible(
              child: Text(
                tr(context, 'chat.usage.context'),
                style: ZType.body.copyWith(color: ZInk.muted(context)),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              trP(context, 'chat.usage.contextValue', [
                compactTokens(context, view.used!),
                compactTokens(context, view.max!),
                _fmtPercent(ratio),
              ]),
              style: _usageNumber(context, ZType.body),
            ),
          ],
        ),
        const SizedBox(height: 8),
        _UsageBar(
          value: ratio,
          height: 10,
          radius: 5,
          track: ZInk.barTrackSoft(context),
          orange: ratio > 0.8,
          gradient: true,
        ),
      ],
    );
  }

  /// R2 — six-class legend: dot (one blue at a stepped opacity), label,
  /// right-aligned share. No per-row bar and no chars (PRD R2).
  Widget _legend(
    BuildContext context,
    List<ContextUsageBreakdownItem> items,
  ) {
    return Padding(
      padding: const EdgeInsets.only(top: 22),
      child: Column(
        children: [
          for (final (i, item) in items.indexed)
            Padding(
              padding: EdgeInsets.only(top: i == 0 ? 0 : 15),
              child: Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: ZInk.usageBlue(context)
                          .withValues(alpha: _legendOpacity(i)),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      tr(context, _breakdownLabelKey(item.source)),
                      style: ZType.sub.copyWith(color: ZInk.muted(context)),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(_fmtPercent(item.percent),
                      style: _usageNumber(context, ZType.sub)),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// R3 — average cache hit rate, one row without a dot.
  Widget _hitRateRow(BuildContext context, double hitRate) {
    return Padding(
      padding: const EdgeInsets.only(top: 26),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(
            child: Text(
              tr(context, 'chat.contextUsage.cacheHitRate'),
              style: ZType.body.copyWith(color: ZInk.muted(context)),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 8),
          Text(_fmtPercent(hitRate), style: _usageNumber(context, ZType.body)),
        ],
      ),
    );
  }

  /// R4 — remaining quota: the 5-hour pill carries its window expiry clock
  /// inline (「重置」stays reserved for reset opportunities, 2026-09-16);
  /// the reset-credit row is the app's entry point. Rows (and the whole
  /// block) hide when their data is absent; nothing renders as a placeholder.
  Widget _remainingSection(BuildContext context) {
    final view = entitlement;
    final limit = view?.limitFor('TOKENS_LIMIT', unit: 3, number: 5);
    // The panel shows what's LEFT of the window, not
    // what's used (bundle PF: clamp(100 - percentage)).
    final percent = view?.remainingPercent(limit);
    final windowClock = switch (limit?.nextResetTime) {
      null => null,
      final ms => EntitlementView.fmtResetClock(
          DateTime.fromMillisecondsSinceEpoch(ms),
        ),
    };
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final pools = controller.pools;
        // Projection: the pools the plan can actually reset (the
        // composition shared with the usage page). A pool the plan has no
        // window for (a V1 plan's weekly coupon) is never credited nor
        // offered by the dialog.
        final resettable = view?.resettablePools(pools) ?? const [];
        final credits = resettable.fold(0, (sum, r) => sum + r.pool.count);
        final earliestReset = switch (view?.earliestResetExpiry(pools)) {
          null => null,
          final at => EntitlementView.fmtResetClock(at),
        };
        final resettableTypes = {for (final r in resettable) r.type};
        if (percent == null && windowClock == null && credits == 0) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: const EdgeInsets.only(top: 26),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                tr(context, 'chat.usage.remaining.title'),
                style: ZType.body.copyWith(
                  fontWeight: FontWeight.w600,
                  color: ZInk.solid(context),
                ),
              ),
              if (percent != null)
                Padding(
                  padding: const EdgeInsets.only(top: 14),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 3),
                        decoration: BoxDecoration(
                          color: ZInk.usageGreen(context)
                              .withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(ZRadius.field),
                        ),
                        child: Text(
                          tr(context, 'chat.usage.limit.fiveHour'),
                          style: ZType.caption.copyWith(
                            height: 1.2,
                            color: ZInk.usageGreen(context),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Text(
                        trP(
                          context,
                          'chat.usage.remaining.left',
                          [_fmtPercentValue(percent)],
                        ),
                        style:
                            ZType.sub.copyWith(color: ZInk.muted(context)),
                      ),
                      if (windowClock != null) ...[
                        const SizedBox(width: 6),
                        Text(
                          windowClock,
                          style: ZType.caption.copyWith(
                              color: ZInk.faint(context)),
                        ),
                      ],
                    ],
                  ),
                ),
              if (credits > 0)
                Container(
                  margin: const EdgeInsets.only(top: 14),
                  padding: const EdgeInsets.symmetric(
                      horizontal: 12, vertical: 9),
                  decoration: BoxDecoration(
                    color: ZInk.hairline(context),
                    borderRadius: BorderRadius.circular(ZRadius.field),
                    border: Border.all(
                      color: ZInk.usageGreen(context)
                          .withValues(alpha: 0.35),
                    ),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Text(
                          earliestReset == null
                              ? trP(context, 'chat.usage.resetCredits',
                                  ['$credits'])
                              : trP(context, 'chat.usage.resetCreditsExpiry',
                                  ['$credits', earliestReset]),
                          style: ZType.sub.copyWith(color: ZInk.muted(context)),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: () => onUseReset(resettableTypes),
                        style: TextButton.styleFrom(
                          backgroundColor: ZInk.usageGreen(context)
                              .withValues(alpha: 0.15),
                          foregroundColor: ZInk.usageGreen(context),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 5),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          textStyle: ZType.sub,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(ZRadius.field),
                          ),
                        ),
                        child: Text(tr(context, 'chat.quota.useReset')),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  /// R5 — three equal-width limit columns, all in remaining
  /// semantics (bundle `PF`: `clamp(100 - percentage)`). 工具调用 is the
  /// monthly built-in tool quota (entitlementMonthlyMcpUsage), ZCode MCP
  /// the server-side aggregate (entitlementServerMcpUsage); a limit absent
  /// from the snapshot drops its column.
  Widget _limitsColumns(BuildContext context) {
    final view = entitlement;
    final fiveHour = view?.remainingPercent(
      view.limitFor('TOKENS_LIMIT', unit: 3, number: 5),
    );
    final toolCalls = view?.remainingPercent(
      view.limitFor('TIME_LIMIT', unit: 5, number: 1),
    );
    final zcodeMcp = view?.remainingPercent(view.serverMcpLimit);
    final columns = <Widget>[
      if (fiveHour != null)
        _limitColumn(
            context, tr(context, 'chat.usage.limit.fiveHour'), fiveHour),
      if (toolCalls != null)
        _limitColumn(
            context, tr(context, 'chat.usage.limit.toolCalls'), toolCalls),
      if (zcodeMcp != null)
        _limitColumn(
            context, tr(context, 'chat.usage.limit.zcodeMcp'), zcodeMcp,
            orange: true),
    ];
    if (columns.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 28),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final (i, column) in columns.indexed) ...[
            if (i > 0) const SizedBox(width: 14),
            Expanded(child: column),
          ],
        ],
      ),
    );
  }

  /// One limit column: title → remaining percentage → mini bar. The fill
  /// color is a fixed per-column tone (the chart scale), not a
  /// usage threshold.
  Widget _limitColumn(
    BuildContext context,
    String name,
    double percent, {
    bool orange = false,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          name,
          style: ZType.sub.copyWith(color: ZInk.muted(context)),
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 5),
        Text(
          _fmtPercentValue(percent),
          style: _usageNumber(context, ZType.bodyStrong),
        ),
        const SizedBox(height: 7),
        _UsageBar(
          value: percent / 100,
          height: 5,
          radius: 3,
          track: ZInk.barTrack(context),
          orange: orange,
        ),
      ],
    );
  }
}

/// Reference-panel tone without a ZColors token: the gradient's deep stop
/// (#4185D5 pixel spec ≈ the color-mix step; same value in both
/// modes, design.md §3b). The old #353535 track moved into
/// [ZInk.barTrackSoft].
const _usageBlueDeep = Color(0xFF4185D5);

/// Rounded track + fill bar of the usage panel. The capacity bar carries
/// the reference's blue gradient, the mini limit bars a flat fill; an
/// orange fill replaces both at their high-usage thresholds.
class _UsageBar extends StatelessWidget {
  final double value;
  final double height;
  final double radius;
  final Color track;
  final bool orange;
  final bool gradient;

  const _UsageBar({
    required this.value,
    required this.height,
    required this.radius,
    required this.track,
    this.orange = false,
    this.gradient = false,
  });

  @override
  Widget build(BuildContext context) {
    final fill = orange ? ZInk.usageOrange(context) : ZInk.usageBlue(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        return Container(
          height: height,
          decoration: BoxDecoration(
            color: track,
            borderRadius: BorderRadius.circular(radius),
          ),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Container(
              width: constraints.maxWidth * value.clamp(0.0, 1.0),
              decoration: BoxDecoration(
                color: gradient && !orange ? null : fill,
                gradient: gradient && !orange
                    ? LinearGradient(
                        colors: [ZInk.usageBlue(context), _usageBlueDeep],
                      )
                    : null,
                borderRadius: BorderRadius.circular(radius),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Legend dot opacity ladder by row index (measured on the reference:
/// 1.0/.82/.64/.5/.42/.38). Extra rows beyond the ladder reuse its last
/// step — the projection can rank more than six sources.
double _legendOpacity(int index) {
  const ladder = [1.0, 0.82, 0.64, 0.5, 0.42, 0.38];
  return ladder[index < ladder.length ? index : ladder.length - 1];
}

/// Tabular-figure value style of the panel (percentages and token counts
/// line up column-wise (tabular-nums). [base] picks
/// the tier — the panel uses [ZType.body], [ZType.sub] and [ZType.bodyStrong].
TextStyle _usageNumber(BuildContext context, TextStyle base) {
  return base.copyWith(
    color: ZInk.solid(context),
    fontFeatures: const [FontFeature.tabularFigures()],
  );
}

/// Mapping: breakdown source → i18n key. Unknown sources
/// render their raw id.
String _breakdownLabelKey(String source) => switch (source) {
  'messages' => 'chat.contextUsage.breakdown.messages',
  'system_prompt' => 'chat.contextUsage.breakdown.systemPrompt',
  'meta_user_context' => 'chat.contextUsage.breakdown.metaUserContext',
  'skills' => 'chat.contextUsage.breakdown.skills',
  'tool_prompt' => 'chat.contextUsage.breakdown.toolPrompt',
  'system_tool_schemas' => 'chat.contextUsage.breakdown.systemTools',
  'mcp_tool_schemas' => 'chat.contextUsage.breakdown.mcpTools',
  _ => source,
};

/// Percent with at most one decimal (maximumFractionDigits: 1).
String _fmtPercent(double ratio) => _fmtPercentValue(ratio * 100);

/// Same formatting for an already-percent value (entitlement percentages
/// arrive as 0..100).
String _fmtPercentValue(double percent) => percent == percent.roundToDouble()
    ? '${percent.round()}%'
    : '${percent.toStringAsFixed(1)}%';

/// ---------------------------------------------------------------- input

/// Slash popup list: the pre-existing ceiling (four dense tiles) before the
/// list scrolls.
const double _kSlashPopupMaxHeight = 260;

/// Minimum height the message list keeps inside its region when the
/// no-keyboard status strip is capped (2026-12-06 overflow fix). The strip's
/// ceiling is the region's height minus this reserve, and the reserve drops
/// to half the region on regions shorter than twice it. 96dp is about three
/// body lines — a readable sliver of transcript above two stacked
/// interaction cards; retune on device if it reads wrong.
const double _kStatusStripListReserve = 96.0;

/// Share of the laid-out chat body the slash popup may claim. The popup
/// rides directly above the composer, and an IME-shrunk body can fall below
/// the four-item list's fixed height — the F 终验 debug build showed
/// `BOTTOM OVERFLOWED BY 20 PIXELS` on a bare `/`. The cap follows the body
/// constraint and the ListView scrolls the remainder.
const double _kSlashPopupBodyFraction = 0.4;

/// Publishes the chat body's laid-out height to the slash popup. The body's
/// MediaQuery keeps the full-screen height (the Scaffold strips the IME
/// inset), so the keyboard-shrunk height is only knowable from the layout
/// constraints — the popup derives its cap from this instead of assuming
/// room for the full list.
class _SlashPopupHeightScope extends InheritedWidget {
  const _SlashPopupHeightScope({
    required this.available,
    required super.child,
  });

  /// Laid-out height of the chat body (the `_mainTabBody` Column slot).
  final double available;

  static double of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_SlashPopupHeightScope>()
          ?.available ??
      double.infinity;

  @override
  bool updateShouldNotify(_SlashPopupHeightScope oldWidget) =>
      oldWidget.available != available;
}

/// One entry in the slash popup: a builtin/custom command or a skill.
/// Type moved to [SlashItem] (slash_items.dart) — shared with the
/// task-search actions tab.
class _SlashCommandBar extends StatelessWidget {
  final String query;
  final List<SlashItem> items;
  final void Function(SlashItem item) onSelect;

  const _SlashCommandBar({
    required this.query,
    required this.items,
    required this.onSelect,
  });

  @override
  Widget build(BuildContext context) {
    final q = query.startsWith('/') || query.startsWith('\$')
        ? query.substring(1)
        : query;
    final matches = q.isEmpty
        ? items
        : items.where(
            (c) => c.name.toLowerCase().startsWith(q.toLowerCase()),
          );
    // Official `/` panel order (4.2.0 `Gln`): commands → skills → subagents.
    // Subagents carry `@`, skills `$`, everything else is a command (the
    // builtin aliases included). Sections never hide: an empty one keeps its
    // header and takes one status row (official `Vln` empty branch).
    final commands = <SlashItem>[];
    final skills = <SlashItem>[];
    final subagents = <SlashItem>[];
    for (final item in matches) {
      if (item.isSubagent) {
        subagents.add(item);
      } else if (item.isSkill) {
        skills.add(item);
      } else {
        commands.add(item);
      }
    }
    final commandsTotal =
        items.where((c) => !c.isSkill && !c.isSubagent).length;
    // The fixed four-item cap overflows a keyboard-shrunk body (the popup
    // sits above the composer); scale it to the body the layout actually
    // gave us and let the ListView scroll the rest.
    final maxHeight = math.min(
      _kSlashPopupMaxHeight,
      _SlashPopupHeightScope.of(context) * _kSlashPopupBodyFraction,
    );
    return Container(
      margin: const EdgeInsets.fromLTRB(14, 4, 14, 0),
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: BoxDecoration(
        color: ZInk.card(context),
        borderRadius: BorderRadius.circular(ZRadius.tile),
      ),
      // Material closest to the tiles so their ink splashes paint (the
      // decorated Container above would otherwise hide them — debug assert).
      child: Material(
        type: MaterialType.transparency,
        child: ListView(
          shrinkWrap: true,
          children: [
            _sectionHeader(context, 'chat.slash.commands.title'),
            if (commands.isEmpty)
              _sectionStatus(
                context,
                commandsTotal == 0
                    ? 'chat.slash.emptyUnavailable'
                    : 'chat.slash.emptyResults',
              )
            else
              for (final command in commands) _entry(context, command),
            _sectionHeader(context, 'chat.slash.skills.title'),
            if (skills.isEmpty)
              _sectionStatus(context, 'chat.slash.skills.empty')
            else
              for (final command in skills) _entry(context, command),
            _sectionHeader(context, 'chat.slash.subagents.title'),
            if (subagents.isEmpty)
              _sectionStatus(context, 'chat.slash.subagents.empty')
            else
              for (final command in subagents) _entry(context, command),
          ],
        ),
      ),
    );
  }

  /// Section header: 32 high, 16 horizontal (aligned with the entry tiles'
  /// left edge), caption weight 600, tracking 0.6. The official panel
  /// uppercases only Latin copy; ZGo applies no extra transform.
  Widget _sectionHeader(BuildContext context, String titleKey) => Container(
        height: 32,
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Text(
          tr(context, titleKey),
          style: ZType.caption.copyWith(
            fontWeight: FontWeight.w600,
            letterSpacing: 0.6,
            color: ZInk.muted(context),
          ),
        ),
      );

  /// One-line status row under a section header (official `Rln`): min
  /// height 40, 16/8 padding, secondary-sub style.
  Widget _sectionStatus(BuildContext context, String textKey) => Container(
        constraints: const BoxConstraints(minHeight: 40),
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Text(
          tr(context, textKey),
          style: ZType.sub.copyWith(color: ZInk.faint(context)),
        ),
      );

  Widget _entry(BuildContext context, SlashItem command) => ListTile(
        dense: true,
        leading: Icon(
          command.isSubagent
              ? ZSymbols.smart_toy
              : command.isSkill
                  ? ZSymbols.extension
                  : ZSymbols.terminal,
          size: 16,
          color: ZInk.iconNeutral(context),
        ),
        title: Text(
          command.isSubagent
              ? '@${command.name}'
              : command.isSkill
                  ? '\$${command.name}'
                  : '/${command.name}',
          style: ZType.body.copyWith(fontFamily: 'monospace'),
        ),
        subtitle: Text(
          command.description,
          style: ZType.caption.copyWith(color: ZInk.faint(context)),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        onTap: () => onSelect(command),
      );
}

class _SkillsPickerSheet extends StatelessWidget {
  final List<SkillEntry> skills;
  final bool loading;
  final void Function(SkillEntry skill) onSelect;
  final Future<void> Function() onRefresh;

  const _SkillsPickerSheet({
    required this.skills,
    required this.loading,
    required this.onSelect,
    required this.onRefresh,
  });

  @override
  Widget build(BuildContext context) {
    final list = skills.where((s) => s.enabled).toList();
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.85,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
              ZSpacing.screen, 4, ZSpacing.screen, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    tr(context, 'chat.skills.title'),
                    style: ZType.heading,
                  ),
                  const Spacer(),
                  IconButton(
                    icon: Icon(
                      ZSymbols.refresh,
                      size: 18,
                      color: ZInk.muted(context),
                    ),
                    tooltip: tr(context, 'tasks.retry'),
                    onPressed: onRefresh,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (loading)
                const Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              else if (list.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    tr(context, 'chat.skills.empty'),
                    style: ZType.body.copyWith(color: ZInk.muted(context)),
                  ),
                )
              else
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final s in list)
                        ListTile(
                          dense: true,
                          leading: Icon(
                            ZSymbols.auto_awesome,
                            size: 18,
                            color: ZInk.warningTone(context),
                          ),
                          title: Text(
                            '\$${s.name}',
                            style: ZType.body.copyWith(
                              fontFamily: 'monospace',
                            ),
                          ),
                          subtitle: s.description != null
                              ? Text(
                                  s.description!,
                                  style: ZType.sub.copyWith(
                                    color: ZInk.faint(context),
                                  ),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                )
                              : null,
                          onTap: () => onSelect(s),
                        ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Composer: rounded container with the text field on top and a
/// control row underneath — left: add-context / mode chip; right: usage
/// ring, model chip, thought chip, send/stop button.
///
/// Stateful: listens to the text controller so the send button's
/// empty-input disabled state updates on every keystroke
/// without rebuilding the whole page.
class _InputBar extends StatefulWidget {
  final TextEditingController controller;
  final bool sending;

  /// Pending attachments count as input for the send button's enabled
  /// state (text is tracked internally via the controller).
  final bool hasAttachments;
  final bool isDraft;
  final ConversationState? state;
  final WorkspacePrep? prep;
  final Map<String, String>? draftConfig;
  final ConversationPort conversation;
  final SessionTruthPort sessionTruth;
  final String? sessionId;

  /// Root commandId of a send suspended pending reconciliation (task
  /// 11-13). Non-null: the suspension chip owns the send slot, the text
  /// field is read-only and [_send]'s page-level guard refuses a submit.
  final String? suspendedCommandId;

  final VoidCallback onSend;

  /// Pending selection quotes of the next send — armed quotes keep the send
  /// button live with an empty composer (the tap then explains what is
  /// missing; quote-only sends do not exist on the wire).
  final bool hasQuotes;

  /// Opens the add-context panel (official ＋ / `chat.composer.actionMenu`);
  /// 附件/目标/工作流/文件/会话/插件 sections live there (design D4).
  final VoidCallback onAddMenu;
  final VoidCallback onModelSheet;
  final VoidCallback onUsage;

  /// Opens the workspace-hook review prompt (R4, design 11-24 §4); null
  /// while nothing is pending.
  final VoidCallback? onWorkspaceHookReview;

  const _InputBar({
    required this.controller,
    required this.sending,
    required this.hasAttachments,
    required this.hasQuotes,
    required this.isDraft,
    required this.state,
    required this.prep,
    required this.draftConfig,
    required this.conversation,
    required this.sessionTruth,
    required this.sessionId,
    this.suspendedCommandId,
    required this.onSend,
    required this.onAddMenu,
    required this.onModelSheet,
    required this.onUsage,
    this.onWorkspaceHookReview,
  });

  @override
  State<_InputBar> createState() => _InputBarState();
}

class _InputBarState extends State<_InputBar> {
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onText);
    _inputFocus = FocusNode()..addListener(_onFocus);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onText);
    _inputFocus.removeListener(_onFocus);
    _inputFocus.dispose();
    super.dispose();
  }

  void _onText() {
    if (mounted) setState(() {});
  }

  /// Short-viewport toggle: the tool row starts collapsed (landscape phones
  /// / folding half-open) and the expand button reveals it temporarily.
  bool _toolsExpanded = false;

  /// Landscape density (mock 方案 B): focusing the input reveals the tool
  /// chips, blur/send takes them back; the ⇅ toggle stays as the manual
  /// entry. Portrait never consults [_toolsExpanded] (toolsVisible is
  /// unconditionally true there), so the listener is inert on tall
  /// viewports.
  late final FocusNode _inputFocus;

  /// Mirrors the last build's short-viewport verdict — the focus listener
  /// must not register a MediaQuery dependency (IME frame cost, spec §8.2).
  bool _shortViewport = false;

  void _onFocus() {
    if (!mounted || !_shortViewport) return;
    setState(() => _toolsExpanded = _inputFocus.hasFocus);
  }

  /// Send-side half of the landscape contract: a send reclaims the tool
  /// row so the post-send transcript keeps the room.
  void _sendAndCollapse() {
    if (_shortViewport && _toolsExpanded) {
      setState(() => _toolsExpanded = false);
    }
    onSend();
  }

  bool get _hasInput =>
      widget.controller.text.trim().isNotEmpty || widget.hasAttachments;

  /// Cross-terminal deletion tombstone (10-06): the sessions-index dropped
  /// this session — the send button greys out (the page keeps the messages
  /// read-only).
  bool get _sessionDeleted {
    final sid = sessionId;
    return sid != null && sessionTruth.isSessionDeleted(sid);
  }

  /// Authoritative subscribe refusal (10-11): the subscribe channel
  /// answered sessionNotFound for this session — same greyed-send form as
  /// [_sessionDeleted], epistemically authoritative (see
  /// _ChatPageState._sessionMissing).
  bool get _sessionMissing {
    final sid = sessionId;
    return sid != null && sessionTruth.isSessionMissing(sid);
  }

  // Field forwarders so the build/helpers below read like the original
  // stateless widget.
  TextEditingController get controller => widget.controller;
  bool get sending => widget.sending;
  bool get isDraft => widget.isDraft;
  ConversationState? get state => widget.state;
  ConversationPort get conversation => widget.conversation;
  SessionTruthPort get sessionTruth => widget.sessionTruth;
  WorkspacePrep? get prep => widget.prep;
  Map<String, String>? get draftConfig => widget.draftConfig;
  String? get sessionId => widget.sessionId;
  bool get suspended => widget.suspendedCommandId != null;
  VoidCallback get onSend => widget.onSend;
  VoidCallback get onAddMenu => widget.onAddMenu;
  VoidCallback get onModelSheet => widget.onModelSheet;
  VoidCallback get onUsage => widget.onUsage;
  VoidCallback? get onWorkspaceHookReview => widget.onWorkspaceHookReview;

  String get _modeValue => isDraft
      ? (draftConfig?['mode'] ?? 'build')
      : (state?.currentMode ?? 'build');

  /// Shared with the subagent detail page's subtitle ([modelLabelOf]):
  /// draft values are `provider/model` composites and get split first
  /// (the first slash, conditional — a bare model id carries no provider;
  /// the model half may keep its own slashes); live sessions keep the
  /// config's bare model + provider pair.
  String get _modelLabel {
    if (isDraft) {
      final picked = draftConfig?['model'] ?? '';
      final value = picked.isNotEmpty
          ? picked
          : '${prep?.option('model')?.currentValue ?? ''}';
      if (value.isEmpty) return '';
      // Conditional split, unlike [_splitModelValue] (which echoes a
      // slash-less value as both provider and model). First slash: the
      // model segment may itself contain '/' (deepseek/deepseek-v4.1-flash).
      final idx = value.indexOf('/');
      return idx > 0
          ? modelLabelOf(value.substring(idx + 1), value.substring(0, idx))
          : modelLabelOf(value, '');
    }
    return modelLabelOf(
      state?.currentModel ?? '',
      '${state?.config?['provider'] ?? ''}',
    );
  }

  String get _thoughtLabel {
    final raw = isDraft
        ? (draftConfig?['thought'] ??
              '${prep?.option('thought_level')?.currentValue ?? ''}')
        : (state?.currentThought ?? '');
    if (raw.isEmpty) return '';
    // Friendly option name (低/高/最高) when prep knows the value.
    for (final o
        in prep?.option('thought_level')?.options ??
            const <ConfigOptionValue>[]) {
      if (o.value == raw) return o.name;
    }
    return raw;
  }

  double? get _usageRatio => state?.contextUsage.ratio;

  /// Visibility keys off option availability, not the current value (PRD
  /// 09-19): a session created with an empty default model config still
  /// gets the pickers. Drafts keep the value-driven visibility (unchanged).
  bool get _modelPickerVisible {
    if (isDraft) return _modelLabel.isNotEmpty;
    final option = prep?.option('model');
    return option != null && option.options.isNotEmpty;
  }

  bool get _thoughtPickerVisible {
    if (isDraft) return _thoughtLabel.isNotEmpty;
    // Judged on the chain result, not its two inputs (design 11-09 §2): a
    // model with its own levels must show the picker even when the stale
    // prep thought_level options and the config snapshot both say none —
    // the chain is a strict superset of the pre-11-09 condition, so a
    // consistent session renders exactly as before.
    return _thoughtChoices.isNotEmpty;
  }

  List<String> get _thoughtChoices => thoughtChoicesOf(
    prep: prep,
    currentModelValue: currentModelValueOf(
      isDraft: isDraft,
      config: state?.config,
      draftConfig: draftConfig,
      prep: prep,
    ),
    configLevels: state?.thoughtLevels ?? const [],
  );

  @override
  Widget build(BuildContext context) {
    // Official stop/send swap (bundle @~1423479, `cn = en && !nn`): the
    // right slot is the stop button only while the composer is empty and
    // the desktop reports canStop (pre-3.15: falls back to isRunning);
    // with input the send button owns the slot.
    final showStop = !suspended &&
        !_hasInput &&
        (state?.effectiveCanStop ?? false);
    // The hint swaps once messages are queued, so typing more
    // keeps appending to the queue instead of looking like a fresh message.
    final queued = state?.queueItems.isNotEmpty ?? false;
    // Composer: icon-only buttons below sm (640), icon+label above.
    final wide = MediaQuery.sizeOf(context).width >= 640;
    // Short viewport (landscape phones, folding half-open; portrait phones
    // are ~844 tall and never trigger): collapse the tool row into an
    // expand toggle so the input line keeps the scarce vertical room.
    final short = MediaQuery.heightOf(context) < 480;
    // Rotating portrait → landscape mid-typing: the input keeps its focus
    // across the turn, but the focus listener only fires on focus *events*
    // — adopt the focused state as the short-viewport verdict flips so the
    // chips match the (still-focused) input.
    if (short && !_shortViewport && _inputFocus.hasFocus) {
      _toolsExpanded = true;
    }
    _shortViewport = short;
    final toolsVisible = !short || _toolsExpanded;
    // Horizontal insets are consumed once by the body-level SafeArea above
    // (aligned message flow and composer); this one only keeps its bottom
    // gesture-bar duty.
    return SafeArea(
      left: false,
      right: false,
      top: false,
      child: Padding(
        // Short viewports: tighten the composer's vertical paddings (with
        // the input's contentPadding below, part of the landscape density
        // budget that keeps the message area usable).
        padding: short
            ? const EdgeInsets.fromLTRB(12, 2, 12, 5)
            : const EdgeInsets.fromLTRB(12, 6, 12, 10),
        child: Container(
          padding: short
              ? const EdgeInsets.fromLTRB(6, 2, 6, 2)
              : const EdgeInsets.fromLTRB(6, 6, 6, 6),
          decoration: BoxDecoration(
            color: ZInk.card(context),
            borderRadius: BorderRadius.circular(ZRadius.tile),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: controller,
                focusNode: _inputFocus,
                readOnly: suspended,
                minLines: 1,
                maxLines: 6,
                style: ZType.body.copyWith(color: ZInk.solid(context)),
                decoration: InputDecoration(
                  hintText: suspended
                      ? tr(context, 'chat.suspend.inputHint')
                      : tr(
                          context,
                          queued
                              ? 'chat.input.hint.queued'
                              : widget.hasQuotes
                              ? 'chat.input.hint.quoted'
                              : 'chat.input.hint',
                        ),
                  hintStyle: TextStyle(color: ZInk.ghost(context)),
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  filled: false,
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: short ? 3 : 8,
                  ),
                  // Short viewports: the tools toggle AND the send cluster
                  // share the input line (true single-row composer); tool
                  // chips drop to a second line only while expanded.
                  suffixIcon: short
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              icon: Icon(
                                _toolsExpanded
                                    ? ZSymbols.unfold_less
                                    : ZSymbols.unfold_more,
                                size: 20,
                                color: ZInk.muted(context),
                              ),
                              tooltip: tr(
                                context,
                                _toolsExpanded
                                    ? 'chat.input.toolsCollapse'
                                    : 'chat.input.toolsExpand',
                              ),
                              onPressed: () => setState(
                                () => _toolsExpanded = !_toolsExpanded,
                              ),
                            ),
                            // Same swap as the wide row below: the
                            // suspension chip owns the slot while the
                            // ledger reconciles; otherwise stop owns it on
                            // an empty composer and send takes it back
                            // once there is input.
                            if (suspended)
                              const _SuspendChip(compact: true)
                            else if (showStop)
                              _StopButton(onStop: () => _stop(context))
                            else
                              _SendButton(
                                enabled: (_hasInput || widget.hasQuotes) &&
                                    !sending &&
                                    !_sessionDeleted &&
                                    !_sessionMissing,
                                sending: sending,
                                onSend: _sendAndCollapse,
                              ),
                          ],
                        )
                      : null,
                ),
                textInputAction: TextInputAction.newline,
              ),
              // Short viewports: compact visual density for the whole tool
              // row (48dp icon buttons shrink ~8dp) — one Theme override
              // instead of per-button tweaks.
              Theme(
                data: short
                    ? Theme.of(context)
                        .copyWith(visualDensity: VisualDensity.compact)
                    : Theme.of(context),
                child: Row(
                children: [
                  // Short viewports keep the tools collapsed (toggle moved
                  // into the TextField suffixIcon), so the whole left cluster
                  // is gated on visibility; the send cluster stays put.
                  if (toolsVisible) ...[
                    // Same 40dp layout width in both viewport modes
                    // (short mode's compact Theme below would do it
                    // anyway): keeps the left cluster's visual rhythm at
                    // 16dp, matching the send/stop side.
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: Icon(
                        ZSymbols.add_circle,
                        size: 20,
                        color: ZInk.muted(context),
                      ),
                      tooltip: tr(context, 'chat.composer.actionMenu'),
                      onPressed: sending ? null : onAddMenu,
                    ),
                    _ControlChip(
                      label: tr(context, 'chat.mode.$_modeValue'),
                      icon: ZSymbols.tune,
                      onTap: () => _pickMode(context),
                      showLabel: wide,
                    ),
                    // Pending workspace-hook review (R4, design 11-24 §4):
                    // ghost icon button with an unread dot, right of the
                    // mode chip; hidden while nothing is pending.
                    if (onWorkspaceHookReview != null)
                      _HookPendingEntry(onTap: onWorkspaceHookReview!),
                  ],
                  if (toolsVisible) const Spacer(),
                  if (toolsVisible && _usageRatio != null)
                    _UsageRing(ratio: _usageRatio!, onTap: onUsage),
                  if (toolsVisible && _modelPickerVisible)
                    ConstrainedBox(
                      constraints: const BoxConstraints(
                        maxWidth: _kControlChipMaxWidth,
                      ),
                      child: _ControlChip(
                        label: _modelLabel.isEmpty
                            ? tr(context, 'chat.composer.modelPlaceholder')
                            : _modelLabel,
                        icon: ZSymbols.memory,
                        onTap: onModelSheet,
                        showLabel: wide,
                        // availability.switchModelConfig (task 11-24 R3).
                        enabled: state?.isActionAllowed('switchModelConfig') ??
                            true,
                      ),
                    ),
                  if (toolsVisible && _thoughtPickerVisible)
                    ConstrainedBox(
                      constraints: const BoxConstraints(
                        maxWidth: _kControlChipMaxWidth,
                      ),
                      child: _ControlChip(
                        label: _thoughtLabel.isEmpty
                            ? tr(context, 'chat.composer.thoughtPlaceholder')
                            : _thoughtLabel,
                        icon: ZSymbols.psychology_alt,
                        onTap: () => _pickThought(context),
                        showLabel: wide,
                        // The thought pick issues the same switchModelConfig
                        // command, so it follows that availability key too.
                        enabled: state?.isActionAllowed('switchModelConfig') ??
                            true,
                      ),
                    ),
                  // The composer stays sendable while a turn
                  // runs — follow-ups queue mid-turn — with the official
                  // swap at the right edge: an empty composer shows stop
                  // (canStop), input shows send (bundle @~1423479; no
                  // side-by-side pair). Kicked never reaches this button:
                  // the full-screen takeover overlay already blocks all
                  // input (single button instance — the collapsed/expanded
                  // landscape states share this row). A cross-terminal
                  // deletion tombstone (10-06) greys the button instead.
                  if (!short)
                    suspended
                        ? const _SuspendChip()
                        : showStop
                        ? _StopButton(onStop: () => _stop(context))
                        : _SendButton(
                            enabled: (_hasInput || widget.hasQuotes) &&
                                !sending &&
                                !_sessionDeleted &&
                                !_sessionMissing,
                            sending: sending,
                            onSend: _sendAndCollapse,
                          ),
                ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Fire-and-forget composer commands (mode/model/stop) have no awaiting
  /// caller: a suspension sentinel must still surface its notice instead of
  /// becoming an unhandled Future error. Non-suspension failures keep the
  /// historical silent shape. [onAck] observes the resolved ack (e.g. the
  /// stop target-changed rejection).
  void _fireCommand(
    Future<dynamic> command, {
    String noticeKey = 'chat.suspend.pending',
    void Function(Object? ack)? onAck,
  }) {
    unawaited(
      // then<void> (not catchError): the future's reified type varies with
      // the transport (test fakes may hand back Future<Map>), and
      // catchError's handler must return that exact type.
      command.then<void>(
        (ack) => onAck?.call(ack),
        onError: (Object e, StackTrace stack) {
          if (e is! CommandSuspendedException) {
            debugPrint('[chat] composer command failed: $e');
            return;
          }
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(tr(context, noticeKey))),
            );
          }
        },
      ),
    );
  }

  Future<void> _pickMode(BuildContext context) async {
    final sid = sessionId;
    final value = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(tr(context, 'chat.sheet.mode')),
        children: [
          RadioGroup<String>(
            groupValue: _modeValue,
            onChanged: (v) =>
                Navigator.pop(context, v ?? _modeValue),
            child: Column(
              children: [
                for (final m in const ['build', 'edit', 'plan', 'yolo'])
                  RadioListTile<String>(
                    dense: true,
                    value: m,
                    title: Text(tr(context, 'chat.mode.$m')),
                    subtitle: Text(tr(context, 'chat.mode.$m.desc')),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    if (value == null || value == _modeValue) return;
    if (isDraft || sid == null) return; // draft chips go through the sheet
    _fireCommand(
      conversation.conversationCommands.switchCollaborationMode(sid, value),
    );
  }

  Future<void> _pickThought(BuildContext context) async {
    final sid = sessionId;
    final choices = _thoughtChoices;
    if (choices.isEmpty) {
      onModelSheet();
      return;
    }
    final value = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(tr(context, 'chat.sheet.thought')),
        children: [
          RadioGroup<String>(
            groupValue: _thoughtLabel,
            onChanged: (v) =>
                Navigator.pop(context, v ?? _thoughtLabel),
            child: Column(
              children: [
                for (final t in choices)
                  RadioListTile<String>(
                    dense: true,
                    value: t,
                    title: Text(t),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    if (value == null || value == _thoughtLabel) return;
    if (isDraft || sid == null) return; // draft chips go through the sheet
    // Pass the config's bare values straight through (the desktop's
    // switchModelConfig wants provider+model, not a composite string — the
    // old join-then-split round trip re-broke model ids containing '/').
    // Config not landed yet → nothing legal to switch; send nothing.
    final provider = '${state?.config?['provider'] ?? ''}';
    final model = '${state?.config?['model'] ?? ''}';
    if (provider.isEmpty || model.isEmpty) return;
    _fireCommand(
      conversation.conversationCommands.switchModelConfig(
        sid,
        provider: provider,
        model: model,
        thought: value,
      ),
      // §12 owns this command's visible terminal; a suspension reuses the
      // sheet's existing pending copy (design 11-13 switchModelConfig).
      noticeKey: 'chat.sheet.switchPending',
    );
  }

  void _stop(BuildContext context) {
    final sid = sessionId;
    if (sid == null) return;
    final st = state;
    // Re-entrancy guard (official web has no stopping UI, research A-2):
    // taps while the wire reports `stopping` or the local optimistic
    // projection is still un-calibrated send nothing.
    if (st != null && (st.stopProjected || st.stopState == 'stopping')) {
      return;
    }
    // Optimistic projection (official click behavior, bundle @~1427647):
    // hide the stop button immediately; the next authoritative control
    // frame recalibrates (canStop back to true restores it).
    st?.optimisticStop();
    _fireCommand(
      // Carry the snapshot's foreground execution (official stop payload,
      // research official-stop-command Q3). No id → empty payload, wire
      // shape identical to before.
      conversation.conversationCommands.stop(
        sid,
        expectedForegroundExecutionId: st?.foregroundExecutionId,
      ),
      // The desktop refused the target: another turn is already running or
      // this one finished before the stop was processed. Never resend
      // (design 11-24 §2); the optimistic projection is calibrated by the
      // next authoritative control frame.
      onAck: (ack) {
        if (!isStopTargetChangedAck(ack) || !mounted) return;
        ScaffoldMessenger.of(this.context).showSnackBar(
          SnackBar(content: Text(tr(this.context, 'chat.stop.targetChanged'))),
        );
      },
    );
  }
}

/// Label-chip width cap (R5, 10-10): server-controlled labels (model /
/// thought option names) are ellipsized past this so the label-mode (≥640)
/// tool row closes its worst-case budget — fixed clusters (~287dp) + two
/// capped chips stay under the 604dp row at 640. The chips stay rigid in
/// the row (no Flexible shares): loose flex shares leave unused share as
/// trailing space after the stop button, detaching the right cluster from
/// the row edge even when nothing overflows.
const double _kControlChipMaxWidth = 150;

class _ControlChip extends StatelessWidget {
  final String label;
  final IconData icon;
  final VoidCallback onTap;

  /// Mobile: below the sm breakpoint the composer controls
  /// are icon-only 28×28 buttons; labels appear on wider layouts.
  final bool showLabel;

  /// Session availability (task 11-24 R3): false greys the chip and drops
  /// its tap handler — the desktop would refuse the command anyway
  /// (`availability.switchModelConfig.allowed`).
  final bool enabled;

  const _ControlChip({
    required this.label,
    required this.icon,
    required this.onTap,
    this.showLabel = true,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final color = enabled ? ZInk.muted(context) : ZInk.ghost(context);
    if (!showLabel) {
      // Icon-only state paints just the glyph, so TalkBack would read an
      // unnamed button. `label` is already the caller's user-visible copy
      // (label mode renders it as Text), so reuse it as the semantics label —
      // zero new keys, zero translation surface. The wrapper stays outside
      // InkWell so the hit test keeps one owner.
      return Semantics(
        button: true,
        label: label,
        child: InkWell(
          borderRadius: BorderRadius.circular(ZRadius.tile),
          onTap: enabled ? onTap : null,
          // Transparent touch box at the 44×48 floor; the painted icon stays
          // ZTile.iconSize (only the hit area grows).
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: zTouchWidth,
              minHeight: zTouchHeight,
            ),
            child: Icon(icon, size: ZTile.iconSize, color: color),
          ),
        ),
      );
    }
    return InkWell(
      borderRadius: BorderRadius.circular(ZRadius.tile),
      onTap: enabled ? onTap : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: ZInk.tile(context),
          borderRadius: BorderRadius.circular(ZRadius.tile),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 12, color: color),
            const SizedBox(width: 4),
            // Loose so the built-in ellipsis engages whenever a caller caps
            // the chip (_kControlChipMaxWidth); inert at intrinsic width.
            Flexible(
              fit: FlexFit.loose,
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ZType.caption.copyWith(
                  color: enabled ? ZInk.soft(context) : ZInk.ghost(context),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}



/// Composer entry of a pending workspace-hook review (R4, design 11-24 §4):
/// a ghost icon button with an unread dot, its accessibility name being the
/// official `chat.workspaceHookPending.label` copy.
class _HookPendingEntry extends StatelessWidget {
  final VoidCallback onTap;

  const _HookPendingEntry({required this.onTap});

  @override
  Widget build(BuildContext context) {
    final label = tr(context, 'chat.hookPending.label');
    return IconButton(
      visualDensity: VisualDensity.compact,
      tooltip: label,
      onPressed: onTap,
      icon: Stack(
        clipBehavior: Clip.none,
        children: [
          Icon(ZSymbols.webhook, size: 20, color: ZInk.muted(context)),
          Positioned(
            right: -1,
            top: 0,
            child: Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                color: ZInk.accentBright(context),
                shape: BoxShape.circle,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Circular context-usage indicator (环形用量).
class _UsageRing extends StatelessWidget {
  final double ratio;
  final VoidCallback onTap;

  const _UsageRing({required this.ratio, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final color = ratio > 0.8 ? ZColors.warning : ZInk.accent(context);
    return IconButton(
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.all(6),
      constraints: const BoxConstraints(),
      tooltip: tr(context, 'chat.more.usage'),
      onPressed: onTap,
      icon: SizedBox(
        width: 18,
        height: 18,
        child: CustomPaint(
          painter: _RingPainter(ratio: ratio, color: color),
          child: Center(
            child: Text(
              '${(ratio * 100).round()}',
              // Deliberate off-scale size: the label has to fit the digits
              // inside an 18px ring; ZType.caption would overflow it.
              style: TextStyle(
                fontSize: 6.5,
                fontWeight: FontWeight.w600,
                fontFamily: zFontFamily,
                fontFamilyFallback: zFontFallback,
                color: color,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  final double ratio;
  final Color color;

  _RingPainter({required this.ratio, required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = size.width * 0.14;
    final rect = Offset.zero & size;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke;
    // background ring
    canvas.drawArc(
      rect.deflate(stroke / 2),
      0,
      2 * 3.1415926,
      false,
      paint..color = color.withValues(alpha: 0.2),
    );
    // value arc
    canvas.drawArc(
      rect.deflate(stroke / 2),
      -3.1415926 / 2,
      2 * 3.1415926 * ratio,
      false,
      paint..color = color,
    );
  }

  @override
  bool shouldRepaint(_RingPainter old) =>
      old.ratio != ratio || old.color != color;
}

class _SendButton extends StatelessWidget {
  final bool enabled;
  final bool sending;
  final VoidCallback onSend;

  const _SendButton({
    required this.enabled,
    required this.sending,
    required this.onSend,
  });

  @override
  Widget build(BuildContext context) {
    // ~30px squircle (ZRadius.mini) with the arrow glyph.
    // The InkWell spans 48px so the touch target stays ≥48.
    return SizedBox(
      width: 48,
      height: 48,
      child: InkWell(
        borderRadius: BorderRadius.circular(ZRadius.mini),
        onTap: enabled ? onSend : null,
        child: Center(
          child: Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color:
                  enabled ? ZInk.accent(context) : ZInk.accentSoft(context, alpha: 0.4),
              borderRadius: BorderRadius.circular(ZRadius.mini),
            ),
            child: Center(
              child: sending
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : Icon(
                      ZSymbols.arrow_upward,
                      size: 18,
                      color: enabled
                          ? Colors.white
                          : Colors.white.withValues(alpha: 0.7),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Send-slot chip while the command ledger reconciles a suspended send
/// (task 11-13). Non-interactive by design: it reports the pending result,
/// the composer's text field and send entry are locked alongside it.
class _SuspendChip extends StatelessWidget {
  /// Short-viewport form: the 48px square suffixIcon slot, spinner only.
  final bool compact;

  const _SuspendChip({this.compact = false});

  /// Stable finder key for widget tests and semantics tooling.
  static const ValueKey<String> chipKey = ValueKey('chat-suspend-chip');

  @override
  Widget build(BuildContext context) {
    final label = compact ? null : tr(context, 'chat.suspend.chip');
    return Tooltip(
      message: tr(context, 'chat.suspend.pending'),
      child: Semantics(
        label: tr(context, 'chat.suspend.pending'),
        liveRegion: true,
        child: Container(
          key: chipKey,
          width: compact ? 48 : null,
          height: compact ? 48 : 32,
          margin: const EdgeInsets.symmetric(horizontal: 4),
          padding: compact
              ? EdgeInsets.zero
              : const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: ZInk.tile(context),
            borderRadius: BorderRadius.circular(ZRadius.mini),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              if (label != null) ...[
                const SizedBox(width: 6),
                Text(
                  label,
                  style: ZType.caption.copyWith(color: ZInk.soft(context)),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _StopButton extends StatelessWidget {
  final VoidCallback onStop;

  const _StopButton({required this.onStop});

  @override
  Widget build(BuildContext context) {
    // Same squircle as the send button (they swap in place).
    return SizedBox(
      width: 48,
      height: 48,
      child: Tooltip(
        message: tr(context, 'tasks.stop'),
        child: InkWell(
          borderRadius: BorderRadius.circular(ZRadius.mini),
          onTap: onStop,
          child: Center(
            child: Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: ZColors.danger.withValues(alpha: 0.2),
                borderRadius: BorderRadius.circular(ZRadius.mini),
              ),
              child: Center(
                child: Icon(ZSymbols.stop, color: ZInk.dangerTone(context), size: 20),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
