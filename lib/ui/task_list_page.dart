import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../protocol/channel_client.dart';
import '../protocol/conversation.dart';
import '../protocol/project_resolver.dart';
import '../protocol/task_groups.dart';
import '../protocol/window_controller.dart';
import '../state/device_session.dart';
import '../state/device_store.dart';
import '../state/task_directory.dart';
import 'automations_page.dart';
import 'chat/chat_page.dart';
import 'chat/copy_mappings.dart';
import 'desktop_settings_page.dart';
import 'device_usage_page.dart';
import 'extension_panels_page.dart';
import 'model_providers_page.dart';
import 'new_task_defaults_page.dart';
import 'off_peak_page.dart';
import 'phase_pill.dart';
import 'remote_page.dart';
import 'task_ordering.dart';
import 'task_search_page.dart';
import 'theme.dart';
import 'ui_settings.dart';
import 'widgets/device_name.dart';
import 'widgets/dropdown_field.dart';
import 'widgets/pressable.dart';
import 'widgets/search_field.dart';
import 'widgets/sheet_scaffold.dart';
import 'widgets/swipe_actions.dart';
import 'widgets/task_branch_chip.dart';

/// Native task list of one device (mobile layout): a connection
/// banner, the "workspaces and tasks" header with stats, and one card per
/// workspace whose rows are the live sessions. Tapping a task opens the
/// NATIVE chat page (no WebView suspend); the WebView stays available from
/// the overflow menu as a fallback.
class TaskListPage extends StatefulWidget {
  final DeviceStore store;
  final DeviceSessionHub hub;
  final Device device;
  final ThemeController? theme;

  /// Test seam: overrides `hub.sessionOf(device.id)` when set.
  @visibleForTesting
  final DeviceSession? sessionOverride;

  /// Test / screenshot seam: pre-select a task in the desktop right pane.
  @visibleForTesting
  final String? initialPaneSessionId;
  @visibleForTesting
  final String? initialPaneTitle;

  /// Task-overview refresh cadence while this page is up (Addendum 3: a
  /// non-active workspace's new chats only arrive via the relay overview —
  /// the desktop push stalls in the background). Tests inject a short one.
  @visibleForTesting
  final Duration overviewInterval;

  const TaskListPage({
    super.key,
    required this.store,
    required this.hub,
    required this.device,
    this.theme,
    this.sessionOverride,
    this.initialPaneSessionId,
    this.initialPaneTitle,
    this.overviewInterval = const Duration(seconds: 30),
  });

  @override
  State<TaskListPage> createState() => _TaskListPageState();
}

class _TaskListPageState extends State<TaskListPage>
    with WidgetsBindingObserver {
  /// Periodic [DeviceSession.refreshTaskOverview] timer; armed while the
  /// page is up, dropped on app pause and dispose (quota-watch cadence
  /// pattern from main.dart).
  Timer? _overviewTimer;
  /// Per-workspace expand overrides, both directions (web model):
  /// absent = default target state — only the ACTIVE workspace (the one
  /// owning the device's live session) is expanded; every other card starts
  /// collapsed. Overrides survive until 收起全部 clears them.
  final Map<String, bool> _expandOverrides = {};

  /// 整理任务 state: grouping (workspace cards / timeline buckets)
  /// and ordering (updated = lastActivityAt, created = createdAt).
  String _groupBy = 'workspace';
  String _sortBy = 'updated';

  /// Card-to-card ordering: `activity` is the default dual-tier order (active
  /// cards by title, idle cards by recency — see [_orderedWorkspaces]),
  /// `nameAsc` / `nameDesc` sort by [workspaceTitle] codepoint order (en/
  /// numbers as usual, CJK by Unicode codepoint — no intl collation).
  String _cardSort = 'activity';

  /// Desktop sidebar 归档 filter: shows only archived task rows (the web
  /// sidebar carries the same entry; empty when nothing is archived).
  bool _showArchived = false;

  /// 归档视图 filter row (design 11-24 §5.1): the search controller feeding
  /// the reused [SearchField], the lower-cased query it mirrors, the
  /// workspace-key project filter (`all` = every project), and the archive
  /// ordering. Only [_archiveSort] persists — the other three reset with the
  /// page, matching the official archives page's local filter state.
  final TextEditingController _archiveSearchCtrl = TextEditingController();
  String _archiveQuery = '';
  String _archiveProject = 'all';
  String _archiveSort = 'updated';

  /// Grouped task view of the current session (3.17.1 direct read): the
  /// resolver caches 30 s, so the page re-asks after [_groupedViewTtl].
  /// Null/empty keeps the flat timeline (R4 silent degrade).
  GroupedTaskView? _groupedView;
  DeviceSession? _groupedViewSession;
  DateTime? _groupedViewLoadedAt;

  /// Grouped-view landing signal (2026-11-19 scroll-perf): the async read
  /// leaves the [build] path entirely, so its result repaints only the list
  /// subtree instead of the whole page.
  final ValueNotifier<int> _groupedViewChanges = ValueNotifier<int>(0);

  /// Page-level counterpart of the task-group resolver's 30 s cache: a
  /// panel open after this window re-pulls (group writes have no push
  /// surface).
  static const _groupedViewTtl = Duration(seconds: 30);

  /// Per-task token-usage futures (3.12.3): one RPC per task per reload
  /// window ([_reloadTasks] clears the map, so a refresh re-issues the
  /// query); a miss completes null and the sheet hides the row (R4).
  final Map<String, Future<TaskTokenUsage?>> _tokenUsage = {};

  /// Organize preferences persist across restarts (the mobile
  /// home stores them in localStorage
  /// `zcode-web-remote-control-mobile-task-home-preferences`, same default).
  static const _organizePrefsKey = 'zgo_task_organize_v1';

  @override
  void initState() {
    super.initState();
    _paneSessionId = widget.initialPaneSessionId;
    _paneTitle = widget.initialPaneTitle;
    _loadOrganizePrefs();
    WidgetsBinding.instance.addObserver(this);
    widget.hub.addListener(_onHubChanged);
    _bindSession();
    _startOverviewCadence(refreshNow: true);
    // The grouped-view read used to be kicked from [build]; it now leaves the
    // build path entirely (2026-11-19 scroll-perf) and lands on its own
    // notifier, so one post-frame ask replaces the per-build guard.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final session = _session;
      if (mounted && session != null) _ensureGroupedView(session);
    });
  }

  @override
  void didUpdateWidget(covariant TaskListPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.hub, widget.hub)) {
      oldWidget.hub.removeListener(_onHubChanged);
      widget.hub.addListener(_onHubChanged);
    }
    if (!identical(oldWidget.sessionOverride, widget.sessionOverride) ||
        oldWidget.device.id != widget.device.id) {
      _bindSession();
    }
  }

  /// The hub forwards every session notify, so the page only reacts to a
  /// session-identity swap here (ensure/suspend). The list itself listens to
  /// the narrow directory signal instead (scroll-perf 2026-11-19).
  void _onHubChanged() {
    if (!mounted) return;
    final session = _session;
    if (identical(session, _listeningSession)) return;
    setState(_bindSession);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && session != null) _ensureGroupedView(session);
    });
  }

  /// Rebinds the two narrow session signals to the current session object.
  void _bindSession() {
    final session = _session;
    if (identical(session, _listeningSession)) return;
    final previous = _listeningSession;
    previous?.taskDirectoryChanges.removeListener(_onDirectoryChanged);
    previous?.connectionChanges.removeListener(_onConnectionChanged);
    _listeningSession = session;
    session?.taskDirectoryChanges.addListener(_onDirectoryChanged);
    session?.connectionChanges.addListener(_onConnectionChanged);
  }

  /// Directory matrix write (spec session-lifecycle.md §10.2): the list
  /// subtree repaints through its own AnimatedBuilder; this callback only
  /// re-arms the grouped-view read.
  void _onDirectoryChanged() {
    final session = _session;
    if (!mounted || session == null) return;
    _ensureGroupedView(session);
  }

  /// Connection-status flip: status/stage/error/open-failure are low
  /// frequency and feed the banner + AppBar, so a page-level repaint is the
  /// cheap correct answer (the list hears this only through the parent).
  void _onConnectionChanged() {
    if (mounted) setState(() {});
  }

  /// App lifecycle (quota-watch pattern): doze stalls the RPCs anyway, so
  /// pausing drops the cadence and a resume refreshes at once instead of
  /// waiting out the next periodic tick.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startOverviewCadence(refreshNow: true);
    } else if (state == AppLifecycleState.paused) {
      _overviewTimer?.cancel();
      _overviewTimer = null;
    }
  }

  /// (Re)arms the periodic task-overview refresh; [refreshNow] also pulls
  /// once immediately (page entry, app resume). The refresh is best-effort
  /// and silent (DeviceSession.refreshTaskOverview) — no spinner, no error
  /// UI: the relay overview usually updates via push anyway.
  void _startOverviewCadence({bool refreshNow = false}) {
    _overviewTimer?.cancel();
    _overviewTimer = Timer.periodic(widget.overviewInterval, (_) {
      unawaited(_pullOverview());
    });
    if (refreshNow) unawaited(_pullOverview());
  }

  /// One cadence pull plus the「最后同步」stamp. [refreshTaskOverview] keeps
  /// its own RPC errors (old rows survive), so the stamp marks the moment the
  /// round finished — it proves the cadence is alive, not that every leg
  /// reached the desktop.
  ///
  /// The stamp lands on [_lastSyncAt] (a ValueNotifier): the timer tick must
  /// not `setState` the page (acceptance 3, 11-19 task-list-scroll).
  Future<void> _pullOverview() async {
    final session = _session;
    if (session == null) return;
    await session.refreshTaskOverview();
    if (!mounted) return;
    _lastSyncAt.value = clock.now();
  }

  /// `hh:mm` of a sync stamp — the 「最后同步」 line only needs the wall clock;
  /// the relative-time family lives in `ui_settings.dart` and is not
  /// borrowed here (i18n spec §4).
  static String _clockLabel(DateTime at) {
    final local = at.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  @override
  void dispose() {
    _overviewTimer?.cancel();
    _openingTask.dispose();
    widget.hub.removeListener(_onHubChanged);
    _listeningSession?.taskDirectoryChanges.removeListener(_onDirectoryChanged);
    _listeningSession?.connectionChanges.removeListener(_onConnectionChanged);
    _lastSyncAt.dispose();
    _groupedViewChanges.dispose();
    _archiveSearchCtrl.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _loadOrganizePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_organizePrefsKey);
    if (raw == null || !mounted) return;
    try {
      final saved = jsonDecode(raw);
      if (saved is! Map) return;
      setState(() {
        if (saved['groupBy'] == 'workspace' ||
            saved['groupBy'] == 'timeline' ||
            saved['groupBy'] == 'unread') {
          _groupBy = saved['groupBy'];
        }
        if (saved['sortBy'] == 'created' || saved['sortBy'] == 'updated') {
          _sortBy = saved['sortBy'];
        }
        if (saved['cardSort'] == 'activity' ||
            saved['cardSort'] == 'nameAsc' ||
            saved['cardSort'] == 'nameDesc') {
          _cardSort = saved['cardSort'];
        }
        if (saved['archiveSort'] == 'created' ||
            saved['archiveSort'] == 'updated') {
          _archiveSort = saved['archiveSort'];
        }
      });
    } catch (_) {}
  }

  Future<void> _saveOrganizePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _organizePrefsKey,
      jsonEncode({
        'groupBy': _groupBy,
        'sortBy': _sortBy,
        'cardSort': _cardSort,
        'archiveSort': _archiveSort,
      }),
    );
  }

  /// Dual-pane desktop selection (≥768px): the task opened in the right
  /// pane instead of a pushed route.
  String? _paneSessionId;
  String? _paneTitle;
  String? _paneInitialComposerText;
  bool _panePinned = false;

  /// The workspace a draft pane was opened in (captured when the pane is
  /// opened, not read live): the chat page uses it to re-point the bridge
  /// before the first send when a reconnect moved the connection elsewhere.
  String? _paneDraftWorkspacePath;

  /// True while a [DeviceSession.reloadTasks] RPC is in flight — the list
  /// is about to be replaced, so the list surfaces go pointer-dead for the
  /// round-trip (no stale-row taps mid-reshuffle; page-level, not per row).
  bool _reloading = false;

  /// True while a task tap must re-point the bridge before it can land
  /// (cold-runtime wake included: the desktop may spend 2-4s starting the
  /// workspace runtime). Kept on its own notifier so flipping it does NOT
  /// rebuild the banner with a just-recorded failure — the toast stays the
  /// single immediate explanation, exactly as before this feature.
  final ValueNotifier<bool> _openingTask = ValueNotifier<bool>(false);

  /// The list's in-flight replace window: a reload round-trip OR an open
  /// that has to (re)point / wake the bridge first. Only the 2dp bar and
  /// the pointer gate ride it — [child] is a stable widget instance, so an
  /// open-flag flip never repaints the banner/rows.
  Widget _busyScope({required Widget child}) {
    return ValueListenableBuilder<bool>(
      valueListenable: _openingTask,
      builder: (context, openingTask, _) {
        final busy = _reloading || openingTask;
        return Column(
          children: [
            if (busy) const _ReloadBar(),
            Expanded(
              child: IgnorePointer(ignoring: busy, child: child),
            ),
          ],
        );
      },
    );
  }

  /// True while the native link is being suspended for the WebView handover
  /// (B-01): all four entry points funnel through [_openRemote], which shows
  /// the wait and refuses a second tap.
  bool _handoverBusy = false;

  /// When the last silent overview pull finished (B-02): the header shows it
  /// as 「最后同步 hh:mm」 so an unchanged list still proves the cadence is
  /// alive. `refreshTaskOverview` absorbs RPC errors internally, so this is
  /// the last *attempt* — never a claim that every leg succeeded.
  ///
  /// A [ValueNotifier] (2026-11-19 scroll-perf): the 30 s cadence writes it
  /// directly, so only the timestamp text repaints — the page-level
  /// [setState] used to rebuild the whole list every tick.
  final ValueNotifier<DateTime?> _lastSyncAt = ValueNotifier<DateTime?>(null);

  /// Task-list narrow listening (2026-11-19 scroll-perf): the session's
  /// directory signal repaints the list subtree; the page-level rebuild only
  /// rides connection-status flips. Chat/relay activity no longer rebuilds
  /// the list (PRD 修复清单 1).
  DeviceSession? _listeningSession;

  /// Layout breakpoint: Tailwind md — single column below, dual ≥768.
  static const double kDualPaneBreakpoint = 768;

  /// Sidebar width (`--workspace-sidebar-panel-width`).
  static const double kSidebarWidth = 264;

  DeviceSession? get _session =>
      widget.sessionOverride ?? widget.hub.sessionOf(widget.device.id);

  bool _isWorkspaceActive(DeviceSession session, Map<String, dynamic> ws) =>
      identical(session.activeWorkspace, ws) ||
      workspaceKeyOf(ws) == workspaceKeyOf(session.activeWorkspace ?? const {});

  /// Whether a NON-active workspace card's rows are still loading, so the
  /// empty-state copy would be a lie (design 11-01 §3). Two sources:
  /// - the workspace's sidecar sessions-index is subscribed but its first
  ///   snapshot has not landed (`false` in [DeviceSession.sidecarReadiness]);
  /// - the session has not landed its first relay overview yet (cold start
  ///   between the bootstrap workspaces and the first task pull) — an
  ///   absent readiness key then means "not loaded", not "no tasks".
  /// An absent key after the overview landed = relay-only rows are the whole
  /// truth, so the empty-state copy is correct.
  bool _cardRowsPending(DeviceSession session, String? dirKey) {
    if (dirKey == null) return false;
    final readiness = session.sidecarReadiness[dirKey];
    if (readiness != null) return !readiness;
    return session.status == DeviceStatus.connected &&
        !session.taskOverviewLoaded;
  }

  /// Whether opening a task/draft must re-point the bridge first. A cold
  /// runtime failure means the previous open failed: even the active
  /// workspace needs a successful re-open to retire its 「休眠」 evidence and
  /// rebuild its live index (the chat subscription alone only warms the
  /// runtime). Provider-not-ready behaves the same way — the retry re-runs
  /// the wake, which re-checks the desktop provider gate.
  bool _needsWorkspaceOpen(DeviceSession session, Map<String, dynamic> ws) =>
      !_isWorkspaceActive(session, ws) ||
      session.lastWorkspaceOpenFailure is WorkspaceOpenRuntimeNotRunning ||
      session.lastWorkspaceOpenFailure is WorkspaceOpenProviderNotReady;

  /// 3.16.2 conversation workspaces (desktop "New task" drafts,
  /// `.zcode/workspace/draft-*`) own no card: the desktop hides them from
  /// its workspace list (`Bbt` default) and their rows display under the
  /// default group through the session's key aliases (design 10-21 A2a).
  /// Live 3.16.2 frames carry no `workspacePurpose` for drafts, so the
  /// shared predicate also matches the path convention.
  static bool _isConversationWorkspace(Map<String, dynamic> ws) =>
      isConversationWorkspace(ws);

  /// Shared expand state for the mobile card and the desktop sidebar folder:
  /// manual override wins, otherwise the active workspace is expanded.
  bool _isWorkspaceExpanded(String key, {required bool isActive}) =>
      _expandOverrides[key] ?? isActive;

  /// Shared header tap: two-way toggle (aria-expanded flips both
  /// ways). The mobile home EXPANDS ONLY (switching workspaces
  /// happens when opening a task — workspace-bridge-open rides the taskId);
  /// the desktop sidebar still switches on tap ([openIfInactive]).
  void _toggleWorkspace(
    DeviceSession session,
    Map<String, dynamic> ws, {
    bool openIfInactive = true,
  }) {
    final isActive = _isWorkspaceActive(session, ws);
    final key = workspaceKeyOf(ws) ?? workspaceTitle(ws);
    if (!isActive && openIfInactive) session.openWorkspace(ws);
    HapticFeedback.lightImpact();
    setState(
      () => _expandOverrides[key] = !_isWorkspaceExpanded(
        key,
        isActive: isActive,
      ),
    );
  }

  /// 收起全部工作区: one-way collapse of every workspace (the
  /// label and icon stay constant; tapping it again just re-collapses).
  void _collapseAllWorkspaces(DeviceSession? session) {
    final workspaces = session?.workspaces ?? const <Map<String, dynamic>>[];
    setState(() {
      for (final ws in workspaces) {
        _expandOverrides[workspaceKeyOf(ws) ?? workspaceTitle(ws)] = false;
      }
    });
  }

  /// 整理任务 ordering: 更新时间 = lastActivityAt (device default),
  /// 创建时间 = createdAt.
  ///
  /// [stabilizeActive] opts the container into the dual-tier activity order
  /// (10-31, extended 11-21 to the timeline and the pinned groups): rows
  /// active within [activeOrderWindow] sort by relay title (codepoint order,
  /// session id tiebreak) so several streaming rows cannot trade places on
  /// every output frame; idle rows keep the recency order. Off by default —
  /// the archive rows keep their pre-10-31 order.
  ///
  /// [sortBy] overrides the home-list [_sortBy]: the archive view carries its
  /// own 排序 choice (design 11-24 §5.2) without touching the home order.
  List<SessionEntry> _sortedEntries(
    List<SessionEntry> entries, {
    bool stabilizeActive = false,
    String? sortBy,
  }) {
    if ((sortBy ?? _sortBy) == 'created') {
      // 创建时间: newest first, session id breaking equal/missing stamps so
      // the order is total (Dart's sort is not stable). Deliberately no
      // title leg — the title is not a stable key here (11-21).
      return [...entries]..sort((a, b) {
        final byCreated = b.createdAt.compareTo(a.createdAt);
        if (byCreated != 0) return byCreated;
        return a.sessionId.compareTo(b.sessionId);
      });
    }
    // 更新时间 (device default): recency by last activity. The merged
    // directory's source order is the relay overview's and appends
    // live-only rows at the tail, so the default must sort actively too.
    // One clock snapshot per sort: the comparator must not re-read the clock
    // mid-sort or tier membership could drift inside one comparison.
    final now = clock.now();
    return [...entries]
      ..sort((a, b) => compareSessionEntriesByUpdated(
            a,
            b,
            now: now,
            stabilizeActive: stabilizeActive,
          ));
  }

  /// Workspace cards ordered by [_cardSort]: the dual-tier activity order by
  /// default (10-31), or the workspace title in codepoint order (A→Z / Z→A
  /// over en, numbers and CJK).
  ///
  /// Activity order uses the SAME key the card chip prints:
  /// `max(lastActivityAt)` over the workspace's non-archived directory rows
  /// (default [TaskDirectory.entriesFor] scope, no `includeArchived`). Wire
  /// entries and synthesized completion entries share this key.
  ///
  /// The order is two-tiered. A card whose key lies inside
  /// [activeOrderWindow] is ACTIVE: the front tier sorts by title codepoint
  /// order (workspace key tiebreak), NOT by the millisecond key, so two live
  /// streaming cards can no longer trade places on every output frame. The
  /// remaining IDLE cards sort behind by key descending — the pre-10-31
  /// recency order, naturally stable now that their keys stop moving. A new
  /// activity event (distance to now ≈ 0) promotes a card into the front tier
  /// on the very next rebuild; crossing the window demotes it on the next
  /// rebuild as well.
  ///
  /// Conversation workspaces own no card (see [_isConversationWorkspace]),
  /// so the gate lives here instead of repeating at each call site. A null
  /// activity key — no workspace key, or an empty non-archived directory (no
  /// tasks at all, or archived only) — is never active and sorts last among
  /// the idle cards. Ties, including null-null, break on the title and then
  /// on the key so the order is total: Dart's sort is not stable, never rely
  /// on the incoming list order. The title modes break title ties on the key
  /// for the same reason; nameDesc is the exact reverse of nameAsc.
  List<Map<String, dynamic>> _orderedWorkspaces(
    DeviceSession session,
    TaskDirectory directory,
  ) {
    if (_cardSort != 'activity') {
      final workspaces = <Map<String, dynamic>>[
        for (final ws in session.workspaces)
          if (!_isConversationWorkspace(ws)) ws,
      ];
      workspaces.sort((a, b) {
        final byTitle = workspaceTitle(a).compareTo(workspaceTitle(b));
        if (byTitle != 0) return byTitle;
        return (workspaceKeyOf(a) ?? '').compareTo(workspaceKeyOf(b) ?? '');
      });
      return _cardSort == 'nameDesc'
          ? workspaces.reversed.toList()
          : workspaces;
    }

    // One clock snapshot per sort: the comparator must not re-read the clock
    // mid-sort or a card's tier could drift inside one comparison.
    final now = clock.now();

    int? activityOf(Map<String, dynamic> ws) {
      final dirKey = workspaceKeyOf(ws);
      if (dirKey == null) return null;
      int? newest;
      for (final (entry, _) in directory.entriesFor(dirKey)) {
        if (newest == null || entry.lastActivityAt > newest) {
          newest = entry.lastActivityAt;
        }
      }
      return newest;
    }

    // Persisted activity fallback (design 11-01 §4): a cold-start card
    // whose sidecar sessions-index has not delivered yet keeps its previous
    // idle position instead of sinking to the bottom and jumping back up.
    int? persistedActivityOf(Map<String, dynamic> ws) {
      final dirKey = workspaceKeyOf(ws);
      if (dirKey == null) return null;
      return session.persistedWorkspaceActivity(dirKey);
    }

    final ordered = <(Map<String, dynamic>, int?, int?)>[
      for (final ws in session.workspaces)
        if (!_isConversationWorkspace(ws))
          (ws, activityOf(ws), persistedActivityOf(ws)),
    ];
    ordered.sort((a, b) {
      final (wsA, activityA, persistedA) = a;
      final (wsB, activityB, persistedB) = b;
      return compareWorkspaceCardsByActivity(
        wsA,
        activityA,
        wsB,
        activityB,
        now,
        fallbackActivityA: persistedA,
        fallbackActivityB: persistedB,
      );
    });
    return [for (final (ws, _, _) in ordered) ws];
  }

  // ------------------------------------------------- merged task data source
  //
  // One merged directory (see [TaskDirectory]): the relay overview carries
  // every workspace's tasks; the active workspace's live sessions-index
  // overrides it per task id. The page filters archived rows; notification
  // consumers keep them observable.

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth >= kDualPaneBreakpoint) {
          return _buildDualPane(context);
        }
        return _buildMobile(context);
      },
    );
  }

  Widget _buildMobile(BuildContext context) {
    final session = _session;
    final online =
        session != null &&
        session.status == DeviceStatus.connected &&
        !session.kicked &&
        (session.error?.isEmpty ?? true) &&
        _keepsBannerOnline(session.lastWorkspaceOpenFailure);
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: Padding(
          padding: const EdgeInsets.only(left: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                tr(context, 'tasks.banner.onlineTitle'),
                style: ZType.heading,
              ),
              Text(
                online
                    ? tr(context, 'tasks.banner.onlineSubtitle')
                    : deviceDisplayName(context, widget.device.label),
                style: ZType.sub.copyWith(
                  color: online
                      ? ZInk.successTone(context)
                      : ZInk.faint(context),
                ),
              ),
            ],
          ),
        ),
        actions: [
          if (widget.theme != null)
            IconButton(
              tooltip: tr(context, 'settings.theme'),
              icon: Icon(switch (widget.theme!.mode) {
                ThemeMode.dark => ZSymbols.palette,
                ThemeMode.light => ZSymbols.palette,
                _ => ZSymbols.palette,
              }, size: 20),
              onPressed: widget.theme!.cycle,
            ),
          _overflowMenu(listActions: true),
        ],
      ),
      body: _listBody(context),
    );
  }

  /// Desktop layout (≥768): IDE-style sidebar (新建/搜索/项目树)
  /// + 1px divider + rounded chat pane — not a shrunk mobile card list.
  Widget _buildDualPane(BuildContext context) {
    // Surfaces come from the ambient theme so the OLED pure-black variant
    // reaches the sidebar/divider without a second token ladder here.
    final background = Theme.of(context).scaffoldBackgroundColor;
    return Scaffold(
      backgroundColor: background,
      // Immersive cutout handling: SafeArea lives inside each column so the
      // sidebar color block and the divider extend behind the cutout / status
      // strip (no Scaffold-background color seam) while content still clears
      // the insets. left/right are explicitly interleaved false so each column
      // pads only its own screen edge — the pane stays flush against the
      // divider even when the far screen edge carries a cutout inset, and
      // vice versa.
      body: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: kSidebarWidth,
            child: ColoredBox(
              color: ZInk.sidebar(context),
              child: SafeArea(
                left: true,
                top: true,
                bottom: true,
                right: false,
                child: _desktopSidebar(context),
              ),
            ),
          ),
          Container(width: 1, color: ZInk.divider(context)),
          Expanded(
            child: SafeArea(
              left: false,
              top: true,
              bottom: true,
              right: true,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(0, 8, 8, 8),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: background,
                    borderRadius: BorderRadius.circular(ZRadius.tile),
                    border: Border.all(color: ZInk.hairline(context)),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(ZRadius.tile),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 320),
                      child: _chatPane(context),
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

  /// IDE sidebar: nav actions → projects tree → device footer.
  Widget _desktopSidebar(BuildContext context) {
    // Directory-scoped like the mobile list (2026-11-19 scroll-perf):
    // connection flips arrive through the page rebuild.
    final current = _session;
    return AnimatedBuilder(
      animation: Listenable.merge([
        _groupedViewChanges,
        if (current != null) current.taskDirectoryChanges,
      ]),
      builder: (context, _) {
        final session = _session;
        final directory = session?.taskDirectory;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 44,
              child: Row(
                children: [
                  IconButton(
                    tooltip: MaterialLocalizations.of(
                      context,
                    ).backButtonTooltip,
                    icon: const Icon(ZSymbols.arrow_back, size: 18),
                    color: ZInk.muted(context),
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  Expanded(
                    child: Text(
                      deviceDisplayName(context, widget.device.label),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ZType.body.copyWith(
                        fontWeight: FontWeight.w600,
                        color: ZInk.solid(context),
                      ),
                    ),
                  ),
                  _overflowMenu(),
                ],
              ),
            ),
            _sidebarNavItem(
              context,
              icon: ZSymbols.add,
              label: tr(context, 'tasks.sidebar.new'),
              shortcut: 'Ctrl+N',
              onTap: () => _startNewTask(),
            ),
            _sidebarNavItem(
              context,
              icon: ZSymbols.search,
              label: tr(context, 'tasks.search'),
              shortcut: 'Ctrl+K',
              // D6: the command-search sheet retired — the sidebar entry
              // opens the unified search page on the actions tab.
              onTap: () => _openTaskSearch(TaskSearchTab.actions),
            ),
            _sidebarNavItem(
              context,
              icon: ZSymbols.extension,
              label: tr(context, 'tasks.sidebar.plugins'),
              shortcut: '',
              onTap: () => _openPluginMarketplaceHint(),
            ),
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 4, 8, 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      tr(context, 'tasks.projects'),
                      style: ZType.sub.copyWith(
                        fontWeight: FontWeight.w600,
                        color: ZInk.faint(context),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: tr(context, 'tasks.collapseAll'),
                    icon: const Icon(ZSymbols.keyboard_double_arrow_up, size: 16),
                    color: ZInk.muted(context),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _collapseAllWorkspaces(_session),
                  ),
                  IconButton(
                    tooltip: tr(context, 'tasks.sidebar.filterSort'),
                    icon: const Icon(ZSymbols.filter_list, size: 16),
                    color: ZInk.muted(context),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _showTidyPanel(context),
                  ),
                  IconButton(
                    tooltip: tr(context, 'tasks.sidebar.archive'),
                    icon: Icon(
                      _showArchived
                          ? ZSymbols.inventory_2
                          : ZSymbols.inventory,
                      size: 16,
                    ),
                    color: _showArchived ? ZInk.accent(context) : ZInk.muted(context),
                    visualDensity: VisualDensity.compact,
                    onPressed: () =>
                        setState(() => _showArchived = !_showArchived),
                  ),
                ],
              ),
            ),
            // Same replace-window discipline as the mobile list (see
            // [_busyScope]): the sidebar tree goes pointer-dead with the
            // same 2dp bar while a reload/open round-trip is in flight.
            Expanded(
              child: _busyScope(
                child: session == null || session.workspaces.isEmpty
                    ? _fallback(context, session)
                    : ListView(
                        padding: zScreenPadding(context,
                            top: 0, bottom: 16, horizontal: 6),
                        children: [
                          ..._desktopPinned(context, session, directory!),
                          for (final ws in _orderedWorkspaces(session, directory))
                            _desktopWorkspaceFolder(
                                context, session, ws, directory),
                        ],
                      ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _sidebarNavItem(
    BuildContext context, {
    required IconData icon,
    required String label,
    required String shortcut,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(ZRadius.field),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Row(
          children: [
            Icon(icon, size: 16, color: ZInk.muted(context)),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                label,
                style: ZType.body.copyWith(color: ZInk.soft(context)),
              ),
            ),
            Text(
              shortcut,
              style: ZType.caption.copyWith(color: ZInk.ghost(context)),
            ),
          ],
        ),
      ),
    );
  }

  /// Pinned rows in the same dual-tier order as the card/sidebar rows
  /// (11-21). [TaskDirectory.pinnedEntries] keeps insertion order only —
  /// ordering is a UI concern (the state layer must not depend on the UI
  /// comparator); without this, concurrent streaming pinned rows would trade
  /// places on every output frame. One clock snapshot per sort.
  List<(SessionEntry, String?)> _orderedPinnedEntries(
    List<(SessionEntry, String?)> rows,
  ) {
    final now = clock.now();
    return [...rows]
      ..sort((a, b) => compareSessionEntriesByUpdated(
            a.$1,
            b.$1,
            now: now,
            stabilizeActive: true,
          ));
  }

  List<Widget> _desktopPinned(
    BuildContext context,
    DeviceSession session,
    TaskDirectory directory,
  ) {
    final pinned = _orderedPinnedEntries(directory.pinnedEntries());
    if (pinned.isEmpty) return const [];
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
        child: Text(
          tr(context, 'tasks.pinned'),
          style: ZType.caption.copyWith(
            fontWeight: FontWeight.w500,
            color: ZInk.ghost(context),
          ),
        ),
      ),
      for (final (e, key) in pinned)
        _desktopTaskRow(
          context,
          session,
          e,
          selected: e.sessionId == _paneSessionId,
          workspace: TaskDirectory.workspaceForKey(session.workspaces, e, key),
        ),
    ];
  }

  Widget _desktopWorkspaceFolder(
    BuildContext context,
    DeviceSession session,
    Map<String, dynamic> ws,
    TaskDirectory directory,
  ) {
    final isActive = _isWorkspaceActive(session, ws);
    final key = workspaceKeyOf(ws) ?? workspaceTitle(ws);
    final expanded = _isWorkspaceExpanded(key, isActive: isActive);
    // Merged directory view: the live index overrides the relay rows per
    // task id; the archive toggle picks its half. Same ordering as the
    // mobile card, including the dual-tier active row order — relay order
    // alone appends live-only rows at the tail.
    final dirKey = workspaceKeyOf(ws);
    final entries = dirKey == null
        ? const <SessionEntry>[]
        : _sortedEntries(
            [
              for (final (e, _) in directory.entriesFor(
                  dirKey, includeArchived: _showArchived))
                e,
            ],
            stabilizeActive: true,
          );
    // C2 parity: sidebar rows under a workspace folder carry the same
    // group palette dot the mobile card rows do (same grouped-view source;
    // a miss on older desktops keeps the plain rows).
    final groupDotOf = _groupDotOf(session, directory);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(ZRadius.field),
          onTap: () => _toggleWorkspace(session, ws),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: Row(
              children: [
                Icon(
                  expanded
                      ? ZSymbols.keyboard_arrow_down
                      : ZSymbols.keyboard_arrow_right,
                  size: 16,
                  color: ZInk.ghost(context),
                ),
                const SizedBox(width: 2),
                Icon(
                  ZSymbols.folder,
                  size: 15,
                  color: ZInk.muted(context),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    workspaceTitle(ws),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ZType.body.copyWith(
                      fontWeight: FontWeight.w500,
                      color: ZInk.soft(context),
                    ),
                  ),
                ),
                // Count on every folder (B7): 0 says the folder is empty.
                Text(
                  '${entries.length}',
                  style: ZType.caption.copyWith(color: ZInk.ghost(context)),
                ),
              ],
            ),
          ),
        ),
        if (expanded) ...[
          for (final e in entries)
            _desktopTaskRow(
              context,
              session,
              e,
              selected: e.sessionId == _paneSessionId,
              indent: true,
              // Per-row resolution: conversation rows display in this
              // folder but still open under their own draft workspace.
              workspace:
                  TaskDirectory.workspaceForKey(session.workspaces, e, dirKey),
              groupDot: groupDotOf[e.sessionId],
            ),
          // Empty-group feedback (B7); the archive filter keeps its own copy.
          // A non-active folder whose rows are still in flight shows the
          // loading spinner instead of the false 「暂无任务」 (design 11-01
          // §3) — not for the archive filter, whose rows come from the relay
          // overview only.
          if (entries.isEmpty &&
              !_showArchived &&
              _cardRowsPending(session, dirKey))
            const Padding(
              padding: EdgeInsets.fromLTRB(24, 4, 8, 8),
              child: SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          else if (entries.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 2, 8, 6),
              child: Text(
                tr(
                  context,
                  _showArchived ? 'tasks.archive.empty' : 'tasks.empty',
                ),
                style: ZType.sub.copyWith(color: ZInk.ghost(context)),
              ),
            ),
        ],
      ],
    );
  }

  Widget _desktopTaskRow(
    BuildContext context,
    DeviceSession session,
    SessionEntry entry, {
    bool selected = false,
    bool indent = false,
    Map<String, dynamic>? workspace,
    Color? groupDot,
  }) {
    final title = entry.title.trim().isEmpty
        ? tr(context, 'tasks.untitled')
        : entry.title;
    final branch = _branchChipOf(session, entry);
    return Padding(
      padding: EdgeInsets.only(left: indent ? 12 : 0),
      child: Material(
        color: selected
            ? Colors.white.withValues(alpha: 0.1)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(ZRadius.field),
        child: InkWell(
          borderRadius: BorderRadius.circular(ZRadius.field),
          onTap: () => _openWorkspaceTask(session, workspace, entry, title),
          onLongPress: () {
            final s = _session;
            if (s != null) _taskActions(context, s, entry);
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                if (groupDot != null) ...[
                  Container(
                    width: ZListRow.dot,
                    height: ZListRow.dot,
                    decoration: BoxDecoration(
                      color: groupDot,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ZType.body.copyWith(
                      fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
                      color: ZInk.solid(context),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                if (branch != null) ...[
                  TaskBranchChip(branchName: branch),
                  const SizedBox(width: 6),
                ],
                Text(
                  relativeTimeShort(context, entry.lastActivityAt),
                  style: ZType.caption.copyWith(color: ZInk.ghost(context)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Right pane: the selected task's chat, or the empty placeholder.
  Widget _chatPane(BuildContext context) {
    final session = _session;
    final id = _paneSessionId;
    final title = _paneTitle;
    if (session == null || title == null) {
      return Center(
        child: Text(
          tr(context, 'tasks.paneHint'),
          style: ZType.body.copyWith(color: ZInk.faint(context)),
        ),
      );
    }
    return ChatPage(
      key: ValueKey('${id ?? 'draft'}-${_paneInitialComposerText ?? ''}'),
      host: session,
      sessionId: id,
      title: title,
      theme: widget.theme,
      embedded: true,
      initialComposerText: _paneInitialComposerText,
      initialPinned: _panePinned,
      draftWorkspacePath: id == null ? _paneDraftWorkspacePath : null,
      workspaceLabel: session.activeWorkspace != null
          ? workspaceTitle(session.activeWorkspace!)
          : null,
      onOpenUsage: () => _openUsage(session),
      offPeakHost: session,
      onOpenOffPeak: () => _openOffPeak(session),
    );
  }

  void _openUsage(DeviceSession session) {
    Navigator.of(context).push(
      zRoute((_) => DeviceUsagePage(session: session)),
    );
  }

  /// Off-peak tasks page — the chat queue card's "去到闲时任务" action (D2).
  void _openOffPeak(DeviceSession session) {
    Navigator.of(context).push(
      zRoute((_) => OffPeakPage(
            store: widget.store,
            hub: widget.hub,
            device: widget.device,
          )),
    );
  }

  /// Opens the unified search page (D6): three sources — actions
  /// (commands + skills, contains-matched, select pre-fills a new chat),
  /// tasks (directory filter with snippets) and files (probed; the page
  /// hides the tab itself when the desktop serves neither method).
  void _openTaskSearch([TaskSearchTab initialTab = TaskSearchTab.all]) {
    final session = _session;
    if (session == null || session.status != DeviceStatus.connected) return;
    Navigator.of(context).push(
      zRoute(
        (_) => TaskSearchPage(
          session: session,
          initialTab: initialTab,
          onOpenTask: (entry, ws) {
            final title = entry.title.trim().isEmpty
                ? tr(context, 'tasks.untitled')
                : entry.title;
            _openWorkspaceTask(session, ws, entry, title);
          },
          onOpenCommand: (item) {
            _openChat(
              title: tr(context, 'tasks.new'),
              initialComposerText: item.insert,
            );
          },
        ),
      ),
    );
  }

  /// Providers entry with the 3.12.3 capability gate (the desktop removed
  /// the `model-provider` channel): a failed probe disables the item and
  /// explains why — a placeholder beats a silently vanishing entry. The
  /// first menu open fires the probe fire-and-forget and answers "unknown"
  /// (tappable; the page itself degrades to its channel-unavailable view),
  /// the cached verdict shapes every later open. Never blocks the menu.
  /// Since 3.14 the desktop serves the `provider-settings` channel — a
  /// known ≥3.14 version always enables the entry, and an unknown version
  /// stays enabled (the page's runtime probe sorts it out).
  bool get _providersSupported {
    final session = _session;
    if (session == null) return false;
    return session.capabilities.providersEntryEnabled;
  }

  Widget _providersMenuItem() {
    final session = _session;
    // The probe answers the disabled-entry verdict for known pre-3.14
    // links (and primes the verdict an unknown version's route decision
    // consumes); a known ≥3.14 link would only log a doomed call.
    if (session != null && session.capabilities.shouldPrimeProviderProbe) {
      unawaited(session.probeModelProvider());
    }
    if (_providersSupported) {
      return Text(tr(context, 'tasks.menu.providers'));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          tr(context, 'tasks.menu.providers'),
          style: ZType.body.copyWith(color: ZInk.faint(context)),
        ),
        const SizedBox(height: 2),
        Text(
          tr(context, 'tasks.menu.providersUnsupported'),
          style: ZType.caption.copyWith(color: ZInk.ghost(context)),
        ),
      ],
    );
  }

  /// App-bar overflow menu. [listActions] prepends the two actions that used
  /// to sit on the narrow-screen title line (refresh / collapse-all, R2
  /// variant A); the dual-pane sidebar leaves it false.
  Widget _overflowMenu({bool listActions = false}) {
    return PopupMenuButton<String>(
      onSelected: _onMenu,
      itemBuilder: (c) => [
        if (listActions) ...[
          PopupMenuItem(
            value: 'refresh',
            child: Row(
              children: [
                const Icon(ZSymbols.refresh, size: 18),
                const SizedBox(width: 8),
                Text(tr(context, 'tasks.refreshAll')),
              ],
            ),
          ),
          PopupMenuItem(
            value: 'collapseAll',
            child: Row(
              children: [
                const Icon(ZSymbols.keyboard_double_arrow_up, size: 18),
                const SizedBox(width: 8),
                Text(tr(context, 'tasks.collapseAll')),
              ],
            ),
          ),
        ],
        PopupMenuItem(
          value: 'automations',
          child: Row(
            children: [
              const Icon(ZSymbols.schedule, size: 18),
              const SizedBox(width: 8),
              Text(tr(context, 'tasks.menu.automations')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'offPeak',
          child: Row(
            children: [
              const Icon(ZSymbols.nights_stay, size: 18),
              const SizedBox(width: 8),
              Text(tr(context, 'tasks.menu.offPeak')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'usage',
          child: Text(tr(context, 'tasks.menu.usage')),
        ),
        PopupMenuItem(
          value: 'extensions',
          enabled: _session != null,
          child: Row(
            children: [
              const Icon(ZSymbols.extension, size: 18),
              const SizedBox(width: 8),
              Text(tr(context, 'tasks.menu.extensions')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'providers',
          enabled: _providersSupported,
          child: _providersMenuItem(),
        ),
        PopupMenuItem(
          value: 'defaults',
          child: Row(
            children: [
              const Icon(ZSymbols.tune, size: 18),
              const SizedBox(width: 8),
              Text(tr(context, 'tasks.menu.defaults')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'deskSet',
          child: Row(
            children: [
              const Icon(ZSymbols.settings, size: 18),
              const SizedBox(width: 8),
              Text(tr(context, 'tasks.menu.deskSet')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'archive',
          child: Row(
            children: [
              Icon(
                _showArchived
                    ? ZSymbols.unarchive
                    : ZSymbols.archive,
              ),
              const SizedBox(width: 8),
              Text(
                tr(
                  context,
                  _showArchived
                      ? 'tasks.action.unarchiveView'
                      : 'tasks.action.archiveView',
                ),
              ),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'web',
          child: Row(
            children: [
              const Icon(ZSymbols.open_in_browser, size: 18),
              const SizedBox(width: 8),
              Text(tr(context, 'tasks.openWeb')),
            ],
          ),
        ),
      ],
    );
  }

  Widget _listBody(BuildContext context) {
    // Narrow listening (2026-11-19 scroll-perf): the list subtree repaints
    // only when the task directory invalidates (spec session-lifecycle.md
    // §10.2) or the grouped-view read lands. Connection-status flips reach
    // this subtree through the page-level rebuild (they are rare); chat /
    // relay / watchdog notifies no longer rebuild the list at all.
    final session = _session;
    final animation = Listenable.merge([
      _groupedViewChanges,
      if (session != null) session.taskDirectoryChanges,
    ]);
    return AnimatedBuilder(
      animation: animation,
      builder: (context, _) {
        final session = _session;
        // One directory read per rebuild (PRD 修复清单 2): the getter is
        // fingerprint-guarded but not free (it hashes the sidecar layers on
        // every call), so every consumer below takes the same view.
        final directory = session?.taskDirectory;
        final banner = _ConnectionBanner(
          session: session,
          handoverBusy: _handoverBusy,
          busy: _reloading,
          onRetry: () async {
            final s = _session;
            if (s != null) await _reloadTasks(s);
          },
          onTakeover: () async {
            final s = _session;
            if (s != null) await _takeoverTasks(s);
          },
          onWeb: _openRemote,
        );
        // Lazy rows: widgets are cheap config
        // objects, ListView.builder only inflates what's near the viewport,
        // so collapse toggles never rebuild the whole list's elements.
        final rows = <Widget>[
          // 连接正常时不放状态卡与 12dp 间距，列表首项直接是分区标题行。
          if (!_bannerOnline(session)) ...[
            banner,
            const SizedBox(height: 12),
          ],
          _headerRow(context, session, directory),
          const SizedBox(height: 12),
          if (session != null && directory != null && _showArchived)
            ..._archiveView(context, session, directory)
          else ...[
            if (session != null && directory != null && _groupBy == 'unread')
              ..._unreadList(context, session, directory)
            else ...[
              if (session != null && directory != null)
                ..._pinnedGroup(context, session, directory),
              if (session == null || session.workspaces.isEmpty)
                _fallback(context, session)
              else if (_groupBy == 'timeline')
                ..._timelineGroups(context, session, directory!)
              else
                for (final ws in _orderedWorkspaces(session, directory!))
                  Padding(
                    // The key must sit on the LIST ITEM root: the sliver's
                    // findChildIndexCallback below uses it to move the element
                    // (and the row State inside the card) when activity
                    // reorders the cards.
                    key: ValueKey(
                      'workspace-card:'
                      '${workspaceKeyOf(ws) ?? workspaceTitle(ws)}',
                    ),
                    padding: const EdgeInsets.only(bottom: ZSpacing.cardGap),
                    child: _workspaceCard(context, session, ws, directory),
                  ),
            ],
          ],
        ];
        // The replace window: while a reload/open RPC is in flight the list
        // is pointer-dead (stale-row taps would act on rows about to
        // reshuffle). The 2dp bar above it is the only visible trace of that
        // window — a pointer-dead list with zero progress read as a hung
        // page.
        return _busyScope(
          child: RefreshIndicator(
            onRefresh: () async => session == null
                ? widget.hub.ensure(widget.device)
                : _reloadTasks(session),
            child: ListView.builder(
              // Always scrollable: a short list (one workspace, no
              // tasks) must still accept the pull gesture for the
              // refresh indicator.
              physics: const AlwaysScrollableScrollPhysics(),
              padding: zScreenPadding(
                  context, top: 12, bottom: 32, horizontal: 12),
              itemCount: rows.length,
              itemBuilder: (context, i) => rows[i],
              // Activity reordering swaps the card order: keyed item roots
              // let the sliver MOVE the element (and the swipe tray State
              // inside it) instead of rebuilding the new occupant with the
              // old slot's state. Unkeyed scaffolding rows return null and
              // keep the plain index reuse.
              findChildIndexCallback: (key) {
                for (var i = 0; i < rows.length; i++) {
                  if (rows[i].key == key) return i;
                }
                return null;
              },
            ),
          ),
        );
      },
    );
  }

  /// 插件市场: the marketplace is managed by the desktop app (the remote
  /// web button has no embedded view either) — surface that honestly.
  Future<void> _openPluginMarketplaceHint() {
    return showZSheet<void>(
      context,
      isScrollControlled: true,
      builder: (sheetCtx) => zSheetScaffold(
        sheetCtx,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
              ZSpacing.screen, 0, ZSpacing.screen, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                tr(sheetCtx, 'tasks.sidebar.plugins'),
                style: ZType.heading,
              ),
              const SizedBox(height: 8),
              Text(
                tr(sheetCtx, 'tasks.sidebar.pluginsHint'),
                style: ZType.body.copyWith(
                  height: 1.6,
                  color: ZInk.faint(sheetCtx),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Section header + tidy / search. Refresh and collapse-all moved into the
  /// overflow menu ([_overflowMenu] `listActions`) so the 360dp title line
  /// keeps enough width for one line (R2, variant A).
  Widget _headerRow(
    BuildContext context,
    DeviceSession? session,
    TaskDirectory? directory,
  ) {
    final workspaces = session?.workspaces.length ?? 0;
    final tasks = directory?.totalTaskCount ?? 0;
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                tr(context, 'tasks.sectionTitle'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: ZType.heading,
              ),
              const SizedBox(height: 2),
              Text(
                trP(context, 'tasks.stats', ['$workspaces', '$tasks']),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ZType.sub.copyWith(color: ZInk.faint(context)),
              ),
              ValueListenableBuilder<DateTime?>(
                valueListenable: _lastSyncAt,
                builder: (context, lastSyncAt, _) {
                  if (lastSyncAt == null) return const SizedBox.shrink();
                  return Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      trP(context, 'tasks.lastSync', [_clockLabel(lastSyncAt)]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ZType.caption.copyWith(color: ZInk.ghost(context)),
                    ),
                  );
                },
              ),
            ],
          ),
        ),
        // Header actions: only tidy / search stay on the title line; refresh
        // and collapse-all live in the overflow menu (variant A). The
        // 48dp tap targets leave 240dp for the title text at 360dp.
        IconButton(
          tooltip: tr(context, 'tasks.tidy'),
          icon: const Icon(ZSymbols.filter_list),
          iconSize: 20,
          color: ZInk.muted(context),
          onPressed: () => _showTidyPanel(context),
        ),
        // 搜索 (D6): the touchscreen entry — the official mobile home has
        // none; second sibling of the tidy button.
        IconButton(
          tooltip: tr(context, 'tasks.search'),
          icon: const Icon(ZSymbols.search),
          iconSize: 20,
          color: ZInk.muted(context),
          onPressed: _openTaskSearch,
        ),
      ],
    );
  }

  /// 整理任务 panel: group (workspace / timeline / unread), task-row sort
  /// (created / updated) and card order (activity / name A→Z / Z→A),
  /// radio-style like the web popover.
  ///
  /// The sheet is its own route: the page-level [setState] below never
  /// rebuilds it (the radio visuals froze on the first selection, B2), so a
  /// StatefulBuilder carries the sheet subtree while the page setState
  /// re-groups / re-sorts the list behind it.
  Future<void> _showTidyPanel(BuildContext context) {
    return showZSheet<void>(
      context,
      isScrollControlled: true,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) => zSheetScaffold(
          sheetCtx,
          child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  ZSpacing.screen, 0, ZSpacing.screen, 8),
              child: Text(
                tr(sheetCtx, 'tasks.tidy.groupLabel'),
                style: ZType.heading,
              ),
            ),
            RadioGroup<String>(
              groupValue: _groupBy,
              onChanged: (v) {
                setState(() => _groupBy = v ?? _groupBy);
                setSheetState(() {});
                _saveOrganizePrefs();
              },
              child: Column(
                children: [
                  for (final (value, label) in [
                    ('workspace', tr(context, 'tasks.tidy.group')),
                    ('timeline', tr(context, 'tasks.tidy.timeline')),
                    ('unread', tr(context, 'tasks.tidy.unread')),
                  ])
                    RadioListTile<String>(
                      value: value,
                      title: Text(label),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                      ),
                    ),
                ],
              ),
            ),
            const Divider(
                height: 1, indent: ZSpacing.screen, endIndent: ZSpacing.screen),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  ZSpacing.screen, 12, ZSpacing.screen, 4),
              child: Text(
                tr(sheetCtx, 'tasks.tidy.sortLabel'),
                style: ZType.sub.copyWith(
                  fontWeight: FontWeight.w600,
                  color: ZInk.faint(sheetCtx),
                ),
              ),
            ),
            RadioGroup<String>(
              groupValue: _sortBy,
              onChanged: (v) {
                setState(() => _sortBy = v ?? _sortBy);
                setSheetState(() {});
                _saveOrganizePrefs();
              },
              child: Column(
                children: [
                  for (final (value, label) in [
                    ('created', tr(context, 'tasks.tidy.sort.created')),
                    ('updated', tr(context, 'tasks.tidy.sort.updated')),
                  ])
                    RadioListTile<String>(
                      value: value,
                      title: Text(label),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                      ),
                    ),
                ],
              ),
            ),
            const Divider(
                height: 1, indent: ZSpacing.screen, endIndent: ZSpacing.screen),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  ZSpacing.screen, 12, ZSpacing.screen, 4),
              child: Text(
                tr(sheetCtx, 'tasks.tidy.cardSortLabel'),
                style: ZType.sub.copyWith(
                  fontWeight: FontWeight.w600,
                  color: ZInk.faint(sheetCtx),
                ),
              ),
            ),
            RadioGroup<String>(
              groupValue: _cardSort,
              onChanged: (v) {
                setState(() => _cardSort = v ?? _cardSort);
                setSheetState(() {});
                _saveOrganizePrefs();
              },
              child: Column(
                children: [
                  for (final (value, label) in [
                    ('activity', tr(context, 'tasks.tidy.cardSort.activity')),
                    ('nameAsc', tr(context, 'tasks.tidy.cardSort.nameAsc')),
                    ('nameDesc', tr(context, 'tasks.tidy.cardSort.nameDesc')),
                  ])
                    RadioListTile<String>(
                      value: value,
                      title: Text(label),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
          ],
          ),
        ),
      ),
    );
  }

  /// "已置顶" group above the workspace cards: one card per pinned
  /// task (title, workspace · time, phase pill).
  List<Widget> _pinnedGroup(
    BuildContext context,
    DeviceSession session,
    TaskDirectory directory,
  ) {
    final pinned = _orderedPinnedEntries(directory.pinnedEntries());
    if (pinned.isEmpty) return const [];
    return [
      Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 8),
        child: Text(
          tr(context, 'tasks.pinned'),
          style: ZType.bodyStrong.copyWith(
            fontWeight: FontWeight.w500,
            color: ZInk.ghost(context),
          ),
        ),
      ),
      for (final (e, key) in pinned)
        Padding(
          key: ValueKey('pinned-card:${e.sessionId}'),
          padding: const EdgeInsets.only(bottom: ZSpacing.cardGap),
          child: _pinnedCard(context, session, directory, e, workspaceKey: key),
        ),
    ];
  }

  Widget _pinnedCard(
    BuildContext context,
    DeviceSession session,
    TaskDirectory directory,
    SessionEntry entry, {
    required String? workspaceKey,
  }) {
    final (phaseLabel, _) = _phaseVisual(entry.phase);
    final title = entry.title.trim().isEmpty
        ? tr(context, 'tasks.untitled')
        : entry.title;
    final branch = _branchChipOf(session, entry);
    // No activeWorkspace fallback here: a pinned task of a foreign workspace
    // must open under its OWN scope (the fallback-built map below), never
    // silently under whatever workspace happens to be active.
    final ws =
        TaskDirectory.workspaceForKey(session.workspaces, entry, workspaceKey);
    final subtitle = [
      if (ws != null) workspaceTitle(ws),
      relativeTimeShort(context, entry.lastActivityAt),
    ].join(' · ');
    return SwipeActionsRow(
      // Identity key: the pinned row's gesture tray follows its task when
      // ANOTHER card's activity reorders the groups (11-19 task-list-scroll).
      key: ValueKey('pinned-${entry.sessionId}'),
      actions: _swipeActions(session, entry,
          sessionOnlyIds: directory.sessionOnlyIds),
      trayRadius: ZRadius.tile,
      childRadius: ZRadius.tile,
      // Swipe tray: only the tint changes — the tray owns the horizontal
      // transform, so the card must not scale under it.
      child: ZPressableCard(
        clipBehavior: Clip.hardEdge,
        scale: false,
        onTap: () => _openWorkspaceTask(session, ws, entry, title),
        onLongPress: () => _taskActions(context, session, entry),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: ZType.bodyStrong.copyWith(
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        if (branch != null) ...[
                          const SizedBox(width: 6),
                          TaskBranchChip(branchName: branch),
                        ],
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ZType.sub.copyWith(color: ZInk.faint(context)),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              PhasePill(label: phaseLabel, phase: entry.phase, solid: true),
            ],
          ),
        ),
      ),
    );
  }

  /// 按时间线 grouping: day buckets (今天 / N 天前 / 上周 / 更早)
  /// with one row per task, each prefixed with its workspace name. Covers
  /// every workspace via the relay task list (web mobile-home semantics).
  /// 3.17.1 task groups (direct sqlite read) render as their own sections
  /// (色点 + 标题) above the day buckets; tasks in no group keep the buckets
  /// untouched.
  List<Widget> _timelineGroups(
    BuildContext context,
    DeviceSession session,
    TaskDirectory directory,
  ) {
    final pairs = directory.allEntries();
    // Bucket membership/order stays time-driven: enumerate in plain recency
    // order so the day buckets keep their newest-first sequence. Each bucket
    // is ordered on its own below (11-21: active rows inside a bucket sort by
    // the stable relay-title key; idle rows keep the recency order).
    final entries = _sortedEntries([for (final (e, _) in pairs) e]);
    final wsKeyOf = {for (final (e, key) in pairs) e.sessionId: key};
    if (entries.isEmpty) {
      return [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 24),
          child: Center(
            child: Text(
              tr(context, 'tasks.empty'),
              style: ZType.body.copyWith(color: ZInk.faint(context)),
            ),
          ),
        ),
      ];
    }
    final grouped = identical(_groupedViewSession, session)
        ? _groupedView
        : null;
    final sections = <Widget>[];
    var claimed = const <String>{};
    if (grouped != null && grouped.groups.isNotEmpty) {
      final byId = {for (final e in entries) e.sessionId: e};
      sections.addAll(
        _groupSections(context, session, directory, grouped, byId, wsKeyOf),
      );
      claimed = {
        // Bucket suppression mirrors the section membership judgment
        // (workspace-bearing join). Pinned members stay claimed on purpose:
        // their only rendering is the 已置顶 card, so a day bucket must not
        // repeat them.
        for (final g in grouped.groups)
          for (final m in grouped.membersOf(g.id))
            if (byId.containsKey(m.taskId) &&
                _memberMatchesDirectory(m, wsKeyOf))
              m.taskId,
      };
    }
    final now = DateTime.now();
    final buckets = <String, List<SessionEntry>>{};
    for (final e in entries) {
      if (claimed.contains(e.sessionId)) continue;
      buckets
          .putIfAbsent(
            _timelineBucketLabel(context, e.lastActivityAt, now),
            () => [],
          )
          .add(e);
    }
    return [
      ...sections,
      for (final bucket in buckets.entries) ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 8, 0, 8),
          child: Text(
            bucket.key,
            style: ZType.bodyStrong.copyWith(
              fontWeight: FontWeight.w500,
              color: ZInk.ghost(context),
            ),
          ),
        ),
        for (final e in _sortedEntries(bucket.value, stabilizeActive: true))
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: _directoryTaskRow(
                context, session, directory, e, wsKeyOf[e.sessionId]),
          ),
      ],
    ];
  }

  /// 未读视图 (R4): every non-archived task carrying `unreadAt`, flat.
  /// `allEntries()` already includes pinned tasks, so a pinned unread task
  /// renders here exactly once and the 已置顶 group is not shown.
  List<Widget> _unreadList(
    BuildContext context,
    DeviceSession session,
    TaskDirectory directory,
  ) {
    if (session.workspaces.isEmpty) return [_fallback(context, session)];
    final pairs = directory.allEntries();
    final unread = [
      for (final (entry, _) in pairs)
        if (entry.raw['unreadAt'] != null) entry,
    ];
    if (unread.isEmpty) {
      return [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 24),
          child: Center(
            child: Text(
              tr(context, 'tasks.noUnread'),
              style: ZType.body.copyWith(color: ZInk.soft(context)),
            ),
          ),
        ),
      ];
    }
    final wsKeyOf = {for (final (entry, key) in pairs) entry.sessionId: key};
    return [
      for (final entry in _sortedEntries(unread, stabilizeActive: true))
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: _directoryTaskRow(
              context, session, directory, entry, wsKeyOf[entry.sessionId]),
        ),
    ];
  }

  /// One row resolved from the merged directory: the workspace map (listed
  /// match or fallback-built scope) feeds both the label prefix and the
  /// open path, so tapping re-points the bridge to the task's TRUE
  /// workspace.
  Widget _directoryTaskRow(
    BuildContext context,
    DeviceSession session,
    TaskDirectory directory,
    SessionEntry entry,
    String? workspaceKey,
  ) {
    final ws =
        TaskDirectory.workspaceForKey(session.workspaces, entry, workspaceKey);
    return _taskRow(
      context,
      session,
      directory,
      entry,
      workspaceLabel: _rowWorkspaceLabel(session, ws),
      workspace: ws,
    );
  }

  /// Kick the grouped-view load when the session changed or the 30 s page
  /// TTL expired; the result lands on [_groupedViewChanges] after the async
  /// read (a miss lands as null → flat view) — never a page-level setState.
  /// The session stamp still guards against a stale answer landing on a
  /// different session.
  void _ensureGroupedView(DeviceSession session) {
    final loadedAt = _groupedViewLoadedAt;
    if (identical(_groupedViewSession, session) &&
        loadedAt != null &&
        DateTime.now().difference(loadedAt) < _groupedViewTtl) {
      return;
    }
    _groupedViewSession = session;
    _groupedViewLoadedAt = DateTime.now();
    session.groupedTaskView().then((view) {
      if (mounted && identical(_groupedViewSession, session)) {
        _groupedView = view;
        _groupedViewChanges.value++;
      }
    });
  }

  /// Group sections in desktop order (ascending sort_order, createdAt
  /// fallback), one header row + its member rows each. A member renders only
  /// when the directory has its row in the member's OWN workspace and the
  /// row is not pinned (desktop renderer: `!pinned && !archived`). Groups
  /// without a visible task render no header. Member rows reuse the shared
  /// task row (workspace prefix label from the member's workspace key).
  List<Widget> _groupSections(
    BuildContext context,
    DeviceSession session,
    TaskDirectory directory,
    GroupedTaskView view,
    Map<String, SessionEntry> byId,
    Map<String, String?> wsKeyOf,
  ) {
    final sections = <Widget>[];
    for (final group in view.orderedGroups()) {
      final members = [
        for (final m in view.membersOf(group.id))
          if (byId[m.taskId] != null &&
              _memberMatchesDirectory(m, wsKeyOf) &&
              // Desktop renderer: `!pinned && !archived`. A pinned task's
              // only rendering is its 已置顶 card (archived rows never enter
              // the directory set, so that half is already filtered).
              byId[m.taskId]!.raw['pinned'] != true)
            m,
      ];
      if (members.isEmpty) continue;
      sections.add(_groupHeader(context, group));
      for (final m in members) {
        sections.add(
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: _directoryTaskRow(
              context,
              session,
              directory,
              byId[m.taskId]!,
              wsKeyOf[m.taskId],
            ),
          ),
        );
      }
    }
    return sections;
  }

  /// Group section header: desktop palette color dot + group title, same
  /// text style as the day-bucket headers.
  Widget _groupHeader(BuildContext context, TaskGroupInfo group) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 8, 0, 8),
      child: Row(
        children: [
          Container(
            width: ZListRow.dot,
            height: ZListRow.dot,
            decoration: BoxDecoration(
              color: _groupColor(group.color),
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              _groupTitle(context, group),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ZType.bodyStrong.copyWith(
                fontWeight: FontWeight.w500,
                color: ZInk.ghost(context),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Default-group title fallback (official `B3` @317021084): the cron /
  /// off-peak default groups (ids `zcode-default-group-cron` /
  /// `zcode-default-group-off-peak`, runtime @947235) resolve an empty or
  /// id-equal wire title through the lexicon — the wire title of a default
  /// group is not guaranteed localized, and the desktop itself falls back
  /// by id. Named groups render their wire title untouched.
  String _groupTitle(BuildContext context, TaskGroupInfo group) {
    if (group.title.isEmpty || group.title == group.id) {
      if (group.id == 'zcode-default-group-cron') {
        return tr(context, 'taskGroup.cronGroupName');
      }
      if (group.id == 'zcode-default-group-off-peak') {
        return tr(context, 'offPeak.sidebar.groupTitle');
      }
    }
    return group.title;
  }

  /// Desktop task-group palette (7 colors on the web; live frames observed
  /// 'purple'/'blue'/...). Unknown names fall back neutral.
  Color _groupColor(String? name) => switch (name) {
    'blue' => ZInk.accent(context),
    'green' => ZColors.success,
    'red' => ZColors.danger,
    'yellow' => ZColors.warning,
    'orange' => ZColors.usageOrange,
    'purple' => ZColors.violet400,
    _ => ZColors.neutral400,
  };

  /// Whether a group member has a live directory row in its OWN workspace —
  /// the desktop joins members on `(workspace_key, task_id)`, not the task
  /// id alone. A dangling member (no desktop task row) can share its id
  /// with a real copy in another workspace; matching by id alone would
  /// render that copy twice. Both spellings normalize through
  /// [ProjectResolver.normalizeProjectRoot] (Windows path fold, POSIX
  /// case-sensitive; identity strings pass through verbatim).
  bool _memberMatchesDirectory(
    TaskGroupMember member,
    Map<String, String?> wsKeyOf,
  ) {
    final rowKey = wsKeyOf[member.taskId];
    if (rowKey == null) return false;
    return ProjectResolver.normalizeProjectRoot(rowKey) ==
        ProjectResolver.normalizeProjectRoot(member.workspaceKey);
  }

  /// B8: taskId → its task group's palette dot. The SAME grouped view the
  /// timeline headers render is the source, so a task grouped under the
  /// cron group (blue) carries the same blue dot in the workspace view —
  /// one membership judgment, both groupings. A member missing from the
  /// directory, sitting in another workspace, or pinned (the 已置顶 card
  /// carries no group dot) contributes nothing. Empty while the grouped
  /// read is in flight or unavailable (R4 silent degrade).
  Map<String, Color> _groupDotOf(
      DeviceSession session, TaskDirectory directory) {
    final grouped = identical(_groupedViewSession, session)
        ? _groupedView
        : null;
    if (grouped == null) return const {};
    final pairs = directory.allEntries();
    final byId = {for (final (e, _) in pairs) e.sessionId: e};
    final wsKeyOf = {for (final (e, key) in pairs) e.sessionId: key};
    final dots = <String, Color>{};
    for (final g in grouped.groups) {
      for (final m in grouped.membersOf(g.id)) {
        final row = byId[m.taskId];
        if (row == null || !_memberMatchesDirectory(m, wsKeyOf)) continue;
        if (row.raw['pinned'] == true) continue;
        dots[m.taskId] = _groupColor(g.color);
      }
    }
    return dots;
  }

  /// Row prefix label: the task's own workspace (timeline grouping), else
  /// the label handed down by the card.
  String? _rowWorkspaceLabel(DeviceSession session, Map<String, dynamic>? ws) {
    if (ws == null) return null;
    return workspaceTitle(ws);
  }

  /// Archive view (归档列表): every archived task on the device,
  /// from the merged task directory, grouped by workspace. Rows long-press
  /// into the shared action sheet (取消归档 / 删除 live there).
  ///
  /// Filter row (design 11-24 §5.3): search + project + ordering sit above
  /// the list; the list and the delete dialog both read
  /// [_filteredArchiveGroups] so the confirmation count and the wire batches
  /// always describe the same scope.
  List<Widget> _archiveView(
    BuildContext context,
    DeviceSession session,
    TaskDirectory directory,
  ) {
    final all = _allArchiveGroups(session, directory);
    if (all.isEmpty) {
      if (_archiveProject != 'all') {
        final stale = _archiveProject;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _archiveProject == stale) {
            _archiveProject = 'all';
          }
        });
      }
      return [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 32),
          child: Center(
            child: Text(
              tr(context, 'tasks.archive.empty'),
              style: ZType.body.copyWith(color: ZInk.faint(context)),
            ),
          ),
        ),
      ];
    }
    // A refresh can drop the selected workspace entirely (last row deleted or
    // unarchived). DropdownButton asserts on a value with no matching item,
    // so an orphaned selection falls back to 所有项目 instead of crashing, and
    // clears [_archiveProject] after the frame so a later reappearance does
    // not silently re-engage the dropped filter.
    final projectOptions = <String, String>{};
    for (final (ws, _) in all) {
      final key = workspaceKeyOf(ws);
      // One option per workspace key: a duplicate entry key would make
      // DropdownButton assert on two matching items.
      if (key != null) {
        projectOptions.putIfAbsent(key, () => workspaceTitle(ws));
      }
    }
    final projectValue =
        _archiveProject == 'all' || projectOptions.containsKey(_archiveProject)
            ? _archiveProject
            : 'all';
    if (projectValue != _archiveProject) {
      final stale = _archiveProject;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _archiveProject == stale) {
          _archiveProject = 'all';
        }
      });
    }
    final groups = _filteredArchiveGroups(all, project: projectValue);
    final filtered = _archiveQuery.trim().isNotEmpty || projectValue != 'all';
    // Delete entry: the four-phase permanent-delete path on 3.18.0+, the
    // 3.17.x soft-hide batch flow otherwise (which goes straight to its own
    // confirmation dialog, no precheck layer). A degraded link (precheck
    // found no permanent-delete pair) reads as the legacy path too. Below
    // 3.17.1 neither capability is on and no entry renders.
    final permanent =
        session.capabilities.archivedPermanentDelete &&
            session.windowControllerAvailable;
    final showDeleteEntry =
        groups.isNotEmpty &&
            (permanent || session.capabilities.archivedDelete);
    final widgets = <Widget>[
      SearchField(
        controller: _archiveSearchCtrl,
        hintText: tr(context, 'tasks.archive.searchHint'),
        clearLabel: tr(context, 'tasks.archive.clearSearch'),
        onChanged: (value) => setState(() => _archiveQuery = value),
        onClear: () => setState(() => _archiveQuery = ''),
      ),
      const SizedBox(height: 8),
      Row(
        children: [
          Expanded(
            child: DropdownField<String>(
              key: const ValueKey('archive-project-filter'),
              value: projectValue,
              decoration: InputDecoration(labelText: tr(context, 'tasks.archive.projectLabel')),
              items: [
                DropdownMenuItem(
                  value: 'all',
                  child: Text(
                    tr(context, 'tasks.archive.allProjects'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                for (final MapEntry(key: key, value: title)
                    in projectOptions.entries)
                  DropdownMenuItem(
                    value: key,
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (v) =>
                  setState(() => _archiveProject = v ?? _archiveProject),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: DropdownField<String>(
              key: const ValueKey('archive-sort'),
              value: _archiveSort,
              decoration: InputDecoration(labelText: tr(context, 'tasks.tidy.sortLabel')),
              items: [
                DropdownMenuItem(
                  value: 'updated',
                  child: Text(
                    tr(context, 'tasks.tidy.sort.updated'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                DropdownMenuItem(
                  value: 'created',
                  child: Text(
                    tr(context, 'tasks.tidy.sort.created'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
              onChanged: (v) {
                final next = v ?? _archiveSort;
                if (next == _archiveSort) return;
                setState(() => _archiveSort = next);
                _saveOrganizePrefs();
              },
            ),
          ),
        ],
      ),
      if (showDeleteEntry)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: () => permanent
                  ? _clearArchiveDialog(session, groups)
                  : _clearArchiveAllLegacy(session, groups),
              style: TextButton.styleFrom(
                foregroundColor: ZInk.dangerTone(context),
              ),
              child: Text(
                tr(
                  context,
                  permanent
                      ? (filtered
                          ? 'tasks.archive.deleteFiltered'
                          : 'tasks.archive.permDeleteAll')
                      : (filtered
                          ? 'tasks.archive.deleteFilteredLegacy'
                          : 'tasks.archive.deleteAll'),
                ),
              ),
            ),
          ),
        ),
    ];
    for (final (ws, entries) in groups) {
      final dirKey = workspaceKeyOf(ws);
      widgets
        ..add(
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 8, 0, 8),
            child: Text(
              workspaceTitle(ws),
              style: ZType.bodyStrong.copyWith(
                fontWeight: FontWeight.w500,
                color: ZInk.ghost(context),
              ),
            ),
          ),
        )
        ..addAll([
          for (final e in entries)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _taskRow(
                context,
                session,
                directory,
                e,
                workspace:
                    TaskDirectory.workspaceForKey(session.workspaces, e, dirKey),
              ),
            ),
        ]);
    }
    if (groups.isEmpty) {
      // The archive itself has rows, but the filter matched none: keep the
      // controls (so the filter can be relaxed) and say so in the list slot.
      widgets.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 32),
          child: Center(
            child: Text(
              tr(context, 'tasks.archive.noResults'),
              style: ZType.body.copyWith(color: ZInk.faint(context)),
            ),
          ),
        ),
      );
    }
    return widgets;
  }

  /// The archive view's workspace groups — one (workspace, sorted entries)
  /// per workspace holding archived rows. Shared by the view builder and
  /// the batch-delete dialog so the confirmation count and the wire batches
  /// can never drift apart. Same activity order as the cards: the key is
  /// the non-archived one, so a workspace whose live directory is empty
  /// (archived rows only) keeps the null key and sorts last — deliberate,
  /// so the archive view never contradicts the home card order. Conversation
  /// rows are keyed to the default group; their archived rows already
  /// surface under that group (no draft header) — [_orderedWorkspaces]
  /// filters those workspaces out.
  ///
  /// UNFILTERED: backs the project dropdown's options and the "archive itself
  /// is empty" verdict, so picking a project cannot collapse the option list.
  /// Keeps the home ordering — [_filteredArchiveGroups] applies [_archiveSort].
  List<(Map<String, dynamic>, List<SessionEntry>)> _allArchiveGroups(
      DeviceSession session, TaskDirectory directory) {
    final groups = <(Map<String, dynamic>, List<SessionEntry>)>[];
    for (final ws in _orderedWorkspaces(session, directory)) {
      final dirKey = workspaceKeyOf(ws);
      final entries = _sortedEntries(dirKey == null
          ? const <SessionEntry>[]
          : [
              for (final (e, _) in directory.entriesFor(dirKey,
                  includeArchived: true))
                e,
            ]);
      if (entries.isNotEmpty) groups.add((ws, entries));
    }
    return groups;
  }

  /// [_allArchiveGroups] narrowed by the filter row (design 11-24 §5.2):
  /// project scope first, then the title-only case-insensitive search, then
  /// the archive ordering. Shared by the list and the delete dialog.
  /// Deliberately no debounce — the archive is one local full read.
  ///
  /// [project] is the resolved dropdown value (the view passes 所有项目 for an
  /// orphaned selection) rather than [_archiveProject], so the list can never
  /// disagree with the control.
  List<(Map<String, dynamic>, List<SessionEntry>)> _filteredArchiveGroups(
    List<(Map<String, dynamic>, List<SessionEntry>)> all, {
    required String project,
  }) {
    final query = _archiveQuery.trim().toLowerCase();
    final result = <(Map<String, dynamic>, List<SessionEntry>)>[];
    for (final (ws, entries) in all) {
      if (project != 'all' && workspaceKeyOf(ws) != project) {
        continue;
      }
      final kept = query.isEmpty
          ? entries
          : [
              for (final e in entries)
                if (e.title.toLowerCase().contains(query)) e,
            ];
      if (kept.isNotEmpty) {
        result.add((ws, _sortedEntries(kept, sortBy: _archiveSort)));
      }
    }
    return result;
  }

  /// 「全部删除」entry of the archive view.
  ///
  /// ≥3.18.0 takes the four-phase path (design 11-24 §4): one dialog that
  /// prechecks every taskId (progress, cancellable), shows the three-section
  /// confirmation, then executes one by one. Aggregation is per-task status —
  /// deleted → succeeded, blocked → skipped, incomplete / throw → failed —
  /// reusing the official `archives.result` three-placeholder copy.
  ///
  /// [groups] is the archive view's filtered scope (design 11-24 §5.3), so
  /// the confirmation count and the wire batches always describe the rows the
  /// list is showing.
  ///
  /// Returns `true` when the call went through the legacy batch flow: either
  /// the session was already degraded before the dialog opened, or the
  /// precheck found the desktop lacks the permanent-delete pair (design
  /// 11-24 §4.5; execute-phase failures never fall back).
  Future<bool> _clearArchiveDialog(
    DeviceSession session,
    List<(Map<String, dynamic>, List<SessionEntry>)> groups,
  ) async {
    final total = groups.fold<int>(0, (n, g) => n + g.$2.length);
    if (total == 0) return false;
    if (!session.windowControllerAvailable) {
      await _clearArchiveAllLegacy(session, groups);
      return true;
    }

    final titles = {
      for (final (_, entries) in groups)
        for (final e in entries)
          e.sessionId: e.title.trim().isEmpty
              ? tr(context, 'tasks.untitled')
              : e.title,
    };
    final degraded = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (_) => _ArchiveClearDialog(
        session: session,
        taskIds: [
          for (final (_, entries) in groups)
            for (final e in entries) e.sessionId,
        ],
        titles: titles,
        onExecuted: (deletedIds) async {
          await _runOp(() async {
            await _reloadTasks(session);
            if (!mounted) return;
            if (deletedIds.contains(_paneSessionId)) {
              setState(() {
                _paneSessionId = null;
                _paneTitle = null;
              });
            }
          });
        },
      ),
    );
    if (!mounted || degraded != true) return false;
    // Flip the archive view entry to the legacy copy/route immediately so a
    // cancelled legacy confirmation does not leave stale permanent-delete copy.
    setState(() {});
    await _clearArchiveAllLegacy(session, groups);
    return true;
  }

  /// Pre-3.18.0 batch delete (`deleteArchivedTasks`, desktop 3.17.1). One
  /// wire batch PER WORKSPACE group — the method addresses a single
  /// workspace scope (the official web splits by source the same way). The
  /// result toast follows the official archives.result copy.
  Future<void> _clearArchiveAllLegacy(
    DeviceSession session,
    List<(Map<String, dynamic>, List<SessionEntry>)> groups,
  ) async {
    final total = groups.fold<int>(0, (n, g) => n + g.$2.length);
    if (total == 0) return;
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogCtx) => AlertDialog(
        title: Text(trP(dialogCtx, 'tasks.archive.deleteTitle', ['$total'])),
        content: Text(tr(dialogCtx, 'tasks.archive.deleteDesc')),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: Text(tr(dialogCtx, 'common.cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogCtx).colorScheme.error,
            ),
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: Text(tr(dialogCtx, 'tasks.archive.deleteAll')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _runOp(() async {
      var ok = 0;
      var failed = 0;
      var skipped = 0;
      for (final (ws, entries) in groups) {
        final res = await session.deleteArchivedAll(
          [for (final e in entries) e.sessionId],
          scope: {
            'workspacePath': ws['workspacePath'],
            if (ws['workspaceIdentity'] != null)
              'workspaceIdentity': ws['workspaceIdentity'],
          },
        );
        // Unexpected answer shapes count as nothing — the reload below is
        // the ground truth for what actually went away.
        if (res is! Map) continue;
        ok += (res['deletedTaskIds'] as List?)?.length ?? 0;
        failed += (res['failedTaskIds'] as List?)?.length ?? 0;
        skipped += (res['skippedTaskIds'] as List?)?.length ?? 0;
      }
      await _reloadTasks(session);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            trP(context, 'tasks.archive.result', ['$ok', '$failed', '$skipped']),
          ),
        ),
      );
    });
  }

  /// Bucket labels (taskTimeline): today / yesterday /
  /// day-count / last week / earlier.
  String _timelineBucketLabel(BuildContext context, int millis, DateTime now) {
    final d = DateTime.fromMillisecondsSinceEpoch(millis);
    final diff = DateTime(
      now.year,
      now.month,
      now.day,
    ).difference(DateTime(d.year, d.month, d.day)).inDays;
    if (diff <= 0) return tr(context, 'tasks.timeline.today');
    if (diff == 1) return tr(context, 'tasks.timeline.yesterday');
    if (diff <= 6) return trP(context, 'tasks.timeline.daysAgo', ['$diff']);
    if (diff <= 13) return tr(context, 'tasks.timeline.lastWeek');
    return tr(context, 'tasks.timeline.earlier');
  }

  /// One workspace card: name + 本地 badge, folder + path, updated-at, task
  /// count + chevron + new-task button; expanded shows the task rows.
  Widget _workspaceCard(
    BuildContext context,
    DeviceSession session,
    Map<String, dynamic> ws,
    TaskDirectory directory,
  ) {
    final isActive = _isWorkspaceActive(session, ws);
    final key = workspaceKeyOf(ws) ?? workspaceTitle(ws);
    final expanded = _isWorkspaceExpanded(key, isActive: isActive);

    final sessions = isActive ? session.sessions : null;
    // Active workspace: the merged directory view (the live sessions-index
    // with its richer phase/interaction overriding the relay rows per task
    // id). Others: relay rows — the web mobile home does the same.
    final dirKey = workspaceKeyOf(ws);
    final cold = dirKey != null && session.coldWorkspaceKeys.contains(dirKey);
    var entries = dirKey == null
        ? const <SessionEntry>[]
        : [
            for (final (e, _) in directory.entriesFor(dirKey)) e,
          ];
    // Dual-tier active row order (10-31): several streaming rows must not
    // trade places on every output frame (see [_sortedEntries]).
    entries = _sortedEntries(entries, stabilizeActive: true);
    final lastActivity = entries.isEmpty
        ? null
        : entries.map((e) => e.lastActivityAt).reduce((a, b) => a > b ? a : b);
    // Highlight: the "current" task row (latest running, else the
    // most recently active) gets a rounded white/10 background.
    final current = _currentEntry(entries);
    // B8: the grouped-view read rides the page listener now (it used to be
    // kicked from this build path); a miss keeps the flat rows.
    final groupDotOf = _groupDotOf(session, directory);

    return Card(
      key: ValueKey('workspace:$key'),
      clipBehavior: Clip.hardEdge,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ZPressRow(
            // mobile home: expand/collapse only — opening happens on task taps
            onTap: () => _toggleWorkspace(session, ws, openIfInactive: false),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                workspaceTitle(ws),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: ZType.bodyStrong,
                              ),
                            ),
                            const SizedBox(width: 6),
                            _kindBadge(context, ws),
                            if (cold) ...[
                              const SizedBox(width: 6),
                              _coldBadge(context),
                            ],
                          ],
                        ),
                        const SizedBox(height: 4),
                        // Path · activity, one caption line (R6): the folder
                        // icon and the separate 更新于 row are gone.
                        Text(
                          [
                            '${ws['workspacePath'] ?? ''}',
                            if (lastActivity != null)
                              relativeTimeShort(context, lastActivity),
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ZType.caption.copyWith(
                            color: ZInk.faint(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  // Count on every card (B7): a 0-task workspace says so
                  // instead of going silent like a broken header.
                  Text(
                    trP(context, 'tasks.taskCount', ['${entries.length}']),
                    style: ZType.caption.copyWith(color: ZInk.faint(context)),
                  ),
                  Icon(
                    expanded
                        ? ZSymbols.keyboard_arrow_up
                        : ZSymbols.keyboard_arrow_down,
                    size: ZTile.iconSize,
                    color: ZInk.ghost(context),
                  ),
                  const SizedBox(width: 4),
                  _newTaskButton(context, session, workspace: ws),
                ],
              ),
            ),
          ),
          if (expanded && (isActive ? sessions != null : true)) ...[
            Divider(height: 1, color: ZInk.divider(context)),
            if ((isActive && sessions != null && !sessions.ready) ||
                (!isActive && entries.isEmpty &&
                    _cardRowsPending(session, dirKey)))
              // Loading gate (design 11-01 §3): the active index before its
              // first snapshot, and a non-active card whose sidecar/overview
              // has not landed yet. The empty-state copy below would claim
              // 「暂无任务」 while the rows are simply still in flight.
              const Padding(
                padding: EdgeInsets.all(16),
                child: Center(
                  child: SizedBox(
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              )
            else if (entries.isEmpty)
              // Empty-group feedback (B7): expanding a 0-task workspace
              // explains itself instead of showing a bare divider.
              Padding(
                padding: const EdgeInsets.all(16),
                child: Center(
                  child: Text(
                    tr(context, 'tasks.empty'),
                    style: ZType.sub.copyWith(color: ZInk.faint(context)),
                  ),
                ),
              )
            else
              for (var i = 0; i < entries.length; i++)
                _taskRow(
                  context,
                  session,
                  directory,
                  entries[i],
                  highlight:
                      current != null &&
                      entries[i].sessionId == current.sessionId,
                  // Resolved per row: a conversation row displays in the
                  // default card but opens under its own draft workspace;
                  // normal rows resolve back to this card's workspace (the
                  // active-workspace identical check still skips the reopen).
                  workspace: TaskDirectory.workspaceForKey(
                    session.workspaces,
                    entries[i],
                    dirKey,
                  ),
                  groupDot: groupDotOf[entries[i].sessionId],
                ),
          ],
        ],
      ),
    );
  }

  /// The row the page highlights: the latest running task, falling
  /// back to the most recently active one.
  static SessionEntry? _currentEntry(List<SessionEntry> entries) {
    SessionEntry? current;
    for (final e in entries) {
      final running = e.phase == 'running' || e.phase == 'prewarming';
      if (running &&
          (current == null || e.lastActivityAt > current.lastActivityAt)) {
        current = e;
      }
    }
    if (current != null || entries.isEmpty) return current;
    return entries.reduce(
      (a, b) => a.lastActivityAt > b.lastActivityAt ? a : b,
    );
  }

  /// Workspace-kind badge (web `workspaceKind.local/conversation/remote`).
  Widget _kindBadge(BuildContext context, Map<String, dynamic> ws) {
    final kind = _isConversationWorkspace(ws)
        ? 'conversation'
        : (ws['kind'] == 'remote' ? 'remote' : 'local');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: ZInk.tile(context),
        borderRadius: BorderRadius.circular(ZRadius.mini),
      ),
      child: Text(
        tr(context, 'tasks.workspaceKind.$kind'),
        style: ZType.caption.copyWith(color: ZInk.faint(context)),
      ),
    );
  }

  /// Per-workspace cold-runtime marker (design 11-17-cold-workspace-badge
  /// §5, mock P1-a): plain text chip, neutral gray, no icon, 6px after the
  /// kind badge. Purely informational — tapping a task still runs the
  /// transparent wake.
  Widget _coldBadge(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: ZInk.tile(context),
        borderRadius: BorderRadius.circular(ZRadius.mini),
      ),
      child: Text(
        tr(context, 'tasks.card.runtimeCold'),
        style: ZType.caption.copyWith(color: ZInk.muted(context)),
      ),
    );
  }

  /// Sidebar "new task": same cold-runtime rule as the card ＋ — a typed
  /// cold-runtime failure means the previous open failed, so re-point the
  /// active workspace first (a successful open retires the card's 「休眠」
  /// evidence). No active workspace means there is nothing to re-point: a
  /// cold-runtime failure still explains the failure on the list; otherwise
  /// the pre-existing draft path runs.
  Future<void> _startNewTask() async {
    final session = _session;
    if (session != null) {
      final ws = session.activeWorkspace;
      if (ws == null) {
        final failure = session.lastWorkspaceOpenFailure;
        if (failure is WorkspaceOpenRuntimeNotRunning ||
            failure is WorkspaceOpenProviderNotReady) {
          _showWorkspaceOpenFailure(failure!);
          return;
        }
      } else if (_needsWorkspaceOpen(session, ws)) {
        final result = await session.openWorkspace(
          ws,
          purpose: WorkspaceOpenPurpose.chatNew,
        );
        if (result is! WorkspaceOpenOpened) {
          if (mounted) _showWorkspaceOpenFailure(result);
          return;
        }
      }
    }
    if (!mounted) return;
    await _openChat(title: tr(context, 'tasks.new'));
  }

  /// ➕ starts a draft chat (createSession fires on first send). In a
  /// non-active workspace card it re-points the bridge first so the draft
  /// lands in that workspace.
  Widget _newTaskButton(
    BuildContext context,
    DeviceSession session, {
    Map<String, dynamic>? workspace,
  }) {
    final newLabel = tr(context, 'tasks.new');
    Future<void> start() async {
      if (workspace != null && _needsWorkspaceOpen(session, workspace)) {
        final result = await session.openWorkspace(
          workspace,
          purpose: WorkspaceOpenPurpose.chatNew,
        );
        if (result is! WorkspaceOpenOpened) {
          if (mounted) _showWorkspaceOpenFailure(result);
          return;
        }
      }
      if (!mounted) return;
      await _openChat(title: newLabel);
    }

    return SizedBox(
      width: zTouchWidth,
      height: zTouchHeight,
      child: IconButton(
        tooltip: newLabel,
        padding: EdgeInsets.zero,
        icon: Icon(
          ZSymbols.add_circle,
          size: 20,
          color: ZInk.muted(context),
        ),
        onPressed: start,
      ),
    );
  }

  /// Branch chip label of [entry]: null unless the row belongs to a
  /// worktree AND the last refresh round cached a branch for its path.
  /// Archived rows never chip — the archive view reuses the shared row
  /// builder, and R2 keeps the chip off archived surfaces.
  String? _branchChipOf(DeviceSession session, SessionEntry entry) {
    if (entry.raw['archived'] == true) return null;
    return session.worktreeBranchFor(entry);
  }

  /// One task row: title + phase pill + relative time. No per-row overflow
  /// button — a long press opens the action sheet.
  /// The current (latest running / most recent) row gets the
  /// rounded white/10 highlight. Rows of other workspaces carry [workspace]
  /// so opening them re-points the bridge (web: workspace-bridge-open with
  /// taskId). Tags: 「等待确认」(pending interaction), 「对话」
  /// (conversation workspace) and the unread dot (`unreadAt`). [groupDot]
  /// marks a task-group member with its group's palette dot — the same
  /// marker the timeline headers render (B8).
  Widget _taskRow(
    BuildContext context,
    DeviceSession session,
    TaskDirectory directory,
    SessionEntry entry, {
    bool highlight = false,
    String? workspaceLabel,
    Map<String, dynamic>? workspace,
    Color? groupDot,
  }) {
    final (phaseLabel, _) = _phaseVisual(entry.phase);
    final title = entry.title.trim().isEmpty
        ? tr(context, 'tasks.untitled')
        : entry.title;
    final branch = _branchChipOf(session, entry);
    final subtitle = [
      if (workspaceLabel != null) workspaceLabel,
      relativeTimeShort(context, entry.lastActivityAt),
    ].join(' · ');
    // Conversation rows merged into the default card (draft-* workspaces)
    // keep their own workspace map, so the row can name its type.
    final conversation =
        workspace != null && _isConversationWorkspace(workspace);
    // Identity-keyed row (2026-11-19 scroll-perf): the State + the swipe
    // tray follow the task id through reorders, and `didUpdateWidget`
    // compares the data record so an unchanged row's subtree is reused.
    return _TaskRowView(
      key: ValueKey('task:${entry.sessionId}'),
      data: (
        title: title,
        subtitle: subtitle,
        phase: entry.phase,
        phaseLabel: phaseLabel,
        branch: branch,
        awaiting: entry.pendingInteraction != null,
        unread: entry.raw['unreadAt'] != null,
        conversation: conversation,
        highlight: highlight,
        groupDot: groupDot,
      ),
      actions: _swipeActions(session, entry,
          sessionOnlyIds: directory.sessionOnlyIds),
      onTap: () => _openWorkspaceTask(session, workspace, entry, title),
      onLongPress: () => _taskActions(context, session, entry),
    );
  }

  /// Left-swipe quick actions shared by the task rows: the same three verbs
  /// the long-press sheet offers for a fast pass over the list (归档 /
  /// 标记未读 / 删除). Delete keeps its confirmation dialog. Colors are
  /// FOREGROUND tones on the neutral tray: the brand accent for archive
  /// ([ZInk.accentBrightText] — the tray is a tile surface, so light
  /// uses the deepened text tone), the sheet's neutral for read/unread,
  /// and the destructive tone for delete — same language as the sheet
  /// entries.
  ///
  /// C1 (10-05) draft awareness: a draft row (sessions-index only, no
  /// registry anchor) can never resolve a registry mutation, so the archive
  /// and unread actions are omitted entirely — unlike the sheet there is no
  /// disabled state to lean on, and a dead tap would only end in the
  /// matches=0 error. Delete stays (V4 deleteSession route). Same gate as
  /// the long-press sheet's four muted registry ops.
  List<SwipeAction> _swipeActions(
    DeviceSession session,
    SessionEntry entry, {
    required Set<String> sessionOnlyIds,
  }) {
    final archived = entry.raw['archived'] == true;
    final unread = entry.raw['unreadAt'] != null;
    final isDraft = sessionOnlyIds.contains(entry.sessionId);
    final archiveFg = ZInk.accentBrightText(context);
    return [
      if (!isDraft)
        SwipeAction(
          icon: archived ? ZSymbols.unarchive : ZSymbols.archive,
          label: tr(
            context,
            archived ? 'tasks.action.unarchive' : 'tasks.action.archive',
          ),
          fgColor: archiveFg,
          onTap: () => _runOp(() async {
            await session.setTaskArchived(entry.sessionId, !archived);
            await _reloadTasks(session);
          }),
        ),
      if (!isDraft)
        SwipeAction(
          icon: unread
              ? ZSymbols.mark_email_read
              : ZSymbols.mark_email_unread,
          label: tr(
            context,
            unread ? 'tasks.action.markRead' : 'tasks.action.markUnread',
          ),
          fgColor: ZInk.soft(context),
          onTap: () => _runOp(() async {
            await session.setTaskUnread(entry.sessionId, !unread);
            await _reloadTasks(session);
          }),
        ),
      SwipeAction(
        icon: ZSymbols.delete,
        label: tr(context, 'tasks.action.delete'),
        fgColor: ZInk.dangerTone(context),
        onTap: () => _deleteTaskDialog(session, entry),
      ),
    ];
  }

  /// `permissionTag`/`userInputTag`: 「等待确认」amber mini-pill.
  /// Opens a task row whatever workspace it lives in: tasks of the active
  /// workspace go straight to chat; others re-point the bridge first
  /// (workspace-bridge-open rides the taskId). The resolve → open decision
  /// is the state layer's ONE shared entry ([DeviceSession.prepareTaskOpen],
  /// also used by notification taps): null there means ownership is
  /// undeterminable — refuse to open instead of silently subscribing under
  /// the active workspace's scope, where the server rejects every command
  /// (proto.sessionNotFound dead page). An aborted open is not a failure and
  /// shows no copy.
  Future<void> _openWorkspaceTask(
    DeviceSession session,
    Map<String, dynamic>? workspace,
    SessionEntry entry,
    String title,
  ) async {
    if (_openingTask.value) return;
    // The open chain can include the cold-runtime wake (2-4s on the
    // desktop); only that window needs the visible replace-window bar.
    final needsOpen =
        workspace == null || _needsWorkspaceOpen(session, workspace);
    if (needsOpen) _openingTask.value = true;
    WorkspaceOpenResult? result;
    try {
      if (workspace == null) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr(context, 'tasks.scopeUnknown'))),
        );
        return;
      }
      result = await session.prepareTaskOpen(entry.sessionId);
    } finally {
      if (mounted) _openingTask.value = false;
    }
    if (result is WorkspaceOpenAborted) return;
    if (result is! WorkspaceOpenOpened) {
      if (!mounted) return;
      if (result == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr(context, 'tasks.scopeUnknown'))),
        );
        return;
      }
      _showWorkspaceOpenFailure(result);
      return;
    }
    if (!mounted) return;
    await _openChat(
      sessionId: entry.sessionId,
      title: title,
      pinned: entry.raw['pinned'] == true,
    );
  }

  /// The open failed: keep the user on the list instead of pushing a chat
  /// that would subscribe under the wrong scope, and say why in the locale.
  /// Only the [WorkspaceOpenRuntimeNotRunning] result means "bridge
  /// attached, runtime cold" — every other failure keeps the pre-existing
  /// unreachable copy (unclassified failures must not be re-labeled), and
  /// an [WorkspaceOpenAborted] open is not a failure: no copy at all.
  void _showWorkspaceOpenFailure(WorkspaceOpenResult result) {
    final key = switch (result) {
      WorkspaceOpenRuntimeNotRunning() => 'tasks.agentRuntimeNotRunning',
      WorkspaceOpenProviderNotReady() => 'tasks.providerNotReady',
      WorkspaceOpenUnreachable() ||
      WorkspaceOpenTransportFailure() =>
        'tasks.workspaceUnreachable',
      WorkspaceOpenOpened() || WorkspaceOpenAborted() => null,
    };
    if (key == null) return;
    // The card's 「休眠」 marker / provider copy already explains the two
    // workspace-level dead ends; a toast would repeat the same fact. The
    // predicate is bound to the failure EVIDENCE, not to banner visibility
    // (the banner no longer carries cold copy since the badge landed) — the
    // marker is the workspace-level explanation now. Every other failure
    // shows a device-level banner reason, so the toast is the only
    // explanation and stays.
    if ((result is WorkspaceOpenRuntimeNotRunning &&
            _coldRuntimeExplainedByCard(_session)) ||
        (result is WorkspaceOpenProviderNotReady &&
            _showsProviderNotReadyBanner(_session))) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(tr(context, key))),
    );
  }

  /// Per-task token-usage cache accessor: the future is shared per task id
  /// until the next [_reloadTasks], so re-opening the sheet between reloads
  /// never re-issues the RPC.
  Future<TaskTokenUsage?> _tokenUsageOf(
    DeviceSession session,
    String taskId,
  ) =>
      _tokenUsage.putIfAbsent(taskId, () => session.taskTokenUsage(taskId));

  /// Token-usage line at the top of the task sheet (3.12.3, lazy one-shot
  /// read): total tokens compacted + model request count. Hidden while the
  /// fetch is empty (pre-3.12.3 desktops, no usage yet) — R4.
  Widget _tokenUsageLine(
    BuildContext sheetCtx,
    DeviceSession session,
    SessionEntry entry,
  ) {
    return FutureBuilder<TaskTokenUsage?>(
      future: _tokenUsageOf(session, entry.sessionId),
      builder: (context, snap) {
        final usage = snap.data;
        if (usage == null ||
            (usage.totalTokens <= 0 && usage.modelRequestCount <= 0)) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: const EdgeInsets.fromLTRB(24, 12, 24, 4),
          child: Text(
            trP(context, 'tasks.tokenUsageLine', [
              compactTokens(context, usage.totalTokens),
              '${usage.modelRequestCount}',
            ]),
            style: ZType.sub.copyWith(color: ZInk.faint(context)),
          ),
        );
      },
    );
  }

  /// Long-press action sheet, task-item menu:
  /// 停止/暂停/继续 (phase-gated) + 置顶 / 重命名 / 归档 / 标记未读 / 删除.
  /// Delete carries the confirm dialog (records cannot be
  /// recovered). Metadata ops run on the zcode-task channel and refresh the
  /// list (the relay also pushes workspace-list-updated).
  ///
  /// Multi-copy rows (registry pollution, design 10-16
  /// multi-copy-home-correction) additionally offer 归属纠正 just above
  /// delete — the user adjudication channel ([_correctHomeDialog]).
  ///
  /// C1 (10-05) draft awareness: a row that exists only in the live
  /// sessions-index (fork draft, no registry anchor) can never resolve a
  /// task mutation (matches=0, research.md R2) — the four registry ops are
  /// disabled (same mute style as the phase gates) while delete stays
  /// available and routes to the V4 session command (see
  /// [_deleteTaskDialog]). sessionOnlyIds is read fresh at sheet open, the
  /// same read point as every other directory view.
  Future<void> _taskActions(
    BuildContext context,
    DeviceSession session,
    SessionEntry entry,
  ) async {
    HapticFeedback.mediumImpact();
    final running = entry.phase == 'running' || entry.phase == 'prewarming';
    final paused = entry.phase.toLowerCase().contains('pause');
    final pinned = entry.raw['pinned'] == true;
    final archived = entry.raw['archived'] == true;
    final unread = entry.raw['unreadAt'] != null;
    final isDraft =
        session.taskDirectory.sessionOnlyIds.contains(entry.sessionId);
    // Copy count of the id (registry pollution, 10-16): > 1 gates the
    // 归属纠正 entry. Read at sheet open — the same read point as every
    // other directory view.
    final copyCount = session.relayTasks
        .where((t) => '${t['taskId'] ?? ''}' == entry.sessionId)
        .length;
    // B9 object title: which workspace the task belongs to, resolved from
    // the merged directory (the same source the grouped views use) with the
    // row's own origin fields as fallback.
    String? wsKey;
    for (final (e, key) in session.taskDirectory.allEntries()) {
      if (e.sessionId == entry.sessionId) {
        wsKey = key;
        break;
      }
    }
    final ws = TaskDirectory.workspaceForKey(session.workspaces, entry, wsKey);
    final sheetTitle = entry.title.trim().isEmpty
        ? tr(context, 'tasks.untitled')
        : entry.title;
    await showZSheet<void>(
      context,
      isScrollControlled: true,
      builder: (sheetCtx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Object title row (B9): the target task first, so a
              // long-press never acts on a guessed row. Same tier as the
              // delete dialog's title; workspace chip beside it.
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 12, 24, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        sheetTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ZType.title,
                      ),
                    ),
                    if (ws != null) ...[
                      const SizedBox(width: 8),
                      ConstrainedBox(
                        // Chip caps its share; a long workspace name
                        // ellipsizes instead of squeezing the title out.
                        constraints: const BoxConstraints(maxWidth: 96),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 1),
                          decoration: BoxDecoration(
                            color: ZInk.tile(sheetCtx),
                            borderRadius:
                                BorderRadius.circular(ZRadius.mini),
                          ),
                          child: Text(
                            workspaceTitle(ws),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: ZType.caption
                                .copyWith(color: ZInk.faint(sheetCtx)),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              _tokenUsageLine(sheetCtx, session, entry),
              // Error TraceID copy (D5, F7): the task-meta `lastError` is
              // the only wire carrier traceId has — the conversation
              // snapshot's status lastError has no such field. Defensive:
              // renders only when the row actually carries one.
              if (entry.lastErrorTraceId case final traceId?)
                ListTile(
                  leading: const Icon(ZSymbols.tag),
                  title: Text(tr(sheetCtx, 'tasks.action.copyTraceId')),
                  onTap: () {
                    Navigator.of(sheetCtx).pop();
                    Clipboard.setData(ClipboardData(text: traceId));
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(tr(context, 'tasks.traceIdCopied')),
                        duration: const Duration(seconds: 1),
                      ),
                    );
                  },
                ),
              ListTile(
                leading: const Icon(ZSymbols.stop_circle),
                title: Text(tr(sheetCtx, 'tasks.stop')),
                enabled: running,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _runOp(() => session.stopTask(entry.sessionId));
                },
              ),
              ListTile(
                leading: const Icon(ZSymbols.pause_circle),
                title: Text(tr(sheetCtx, 'tasks.pause')),
                enabled: running,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _runOp(() => session.pauseTask(entry.sessionId));
                },
              ),
              ListTile(
                leading: const Icon(ZSymbols.play_circle),
                title: Text(tr(sheetCtx, 'tasks.resume')),
                enabled: paused,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _runOp(() => session.resumeTask(entry.sessionId));
                },
              ),
              ListTile(
                leading: Icon(
                  pinned ? ZSymbols.push_pin : ZSymbols.push_pin,
                ),
                title: Text(
                  tr(
                    sheetCtx,
                    pinned ? 'tasks.action.unpin' : 'tasks.action.pin',
                  ),
                ),
                enabled: !isDraft,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _runOp(() async {
                    await session.setTaskPinned(entry.sessionId, !pinned);
                    await _reloadTasks(session);
                  });
                },
              ),
              ListTile(
                leading: const Icon(ZSymbols.drive_file_rename),
                title: Text(tr(sheetCtx, 'tasks.action.rename')),
                enabled: !isDraft,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _renameTaskDialog(session, entry);
                },
              ),
              ListTile(
                leading: archived
                    ? const Icon(ZSymbols.unarchive)
                    : const Icon(ZSymbols.archive),
                title: Text(
                  tr(
                    sheetCtx,
                    archived
                        ? 'tasks.action.unarchive'
                        : 'tasks.action.archive',
                  ),
                ),
                enabled: !isDraft,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _runOp(() async {
                    await session.setTaskArchived(entry.sessionId, !archived);
                    await _reloadTasks(session);
                  });
                },
              ),
              ListTile(
                leading: Icon(
                  unread
                      ? ZSymbols.mark_email_read
                      : ZSymbols.mark_email_unread,
                ),
                title: Text(
                  tr(
                    sheetCtx,
                    unread
                        ? 'tasks.action.markRead'
                        : 'tasks.action.markUnread',
                  ),
                ),
                enabled: !isDraft,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _runOp(() async {
                    await session.setTaskUnread(entry.sessionId, !unread);
                    await _reloadTasks(session);
                  });
                },
              ),
              if (copyCount > 1)
                ListTile(
                  leading: const Icon(ZSymbols.home_work),
                  title: Text(tr(sheetCtx, 'tasks.action.correctHome')),
                  onTap: () {
                    Navigator.of(sheetCtx).pop();
                    _correctHomeDialog(session, entry);
                  },
                ),
              ListTile(
                leading: Icon(
                  ZSymbols.delete,
                  color: ZInk.dangerTone(sheetCtx),
                ),
                title: Text(
                  tr(sheetCtx, 'tasks.action.delete'),
                  style: TextStyle(color: ZInk.dangerTone(sheetCtx)),
                ),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _deleteTaskDialog(session, entry);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 归属纠正 (design 10-16 multi-copy-home-correction R2/层 3): the
  /// multi-copy id's rows are listed as radio candidates (workspace name +
  /// status + time). The row the list currently shows — the directory's
  /// anchored/cold pick, [DeviceSession.relayHomeRowOf] — is preselected
  /// AND tagged 当前显示 (one selection, two uses). Confirm writes the
  /// anchor (source ④, [DeviceSession.correctTaskHome]) and optionally
  /// deletes the other copies with their OWN per-copy scopes; the list
  /// reloads right after, like the other sheet flows.
  Future<void> _correctHomeDialog(
    DeviceSession session,
    SessionEntry entry,
  ) async {
    final candidates = [
      for (final task in session.relayTasks)
        if ('${task['taskId'] ?? ''}' == entry.sessionId) task,
    ];
    if (candidates.length < 2) return; // sheet was opened on a stale count
    // Locate the shown row among the candidates by copy identity
    // (workspacePath+workspaceIdentity field equality) — NOT by comparing
    // candidate keys against the group key: relay row keys are
    // path-spelled while the group key may be canonical workspaceKeyOf
    // spelling, so a raw comparison never matches (design P2-7).
    final shownRow = session.relayHomeRowOf(entry.sessionId);
    var shownIndex = 0;
    if (shownRow != null) {
      for (var i = 0; i < candidates.length; i++) {
        if (_sameRelayCopy(candidates[i], shownRow)) {
          shownIndex = i;
          break;
        }
      }
    }
    // Workspace display name: the listed workspace matched by
    // workspacePath, else [workspaceTitle]'s own fallback chain (path last
    // segment → identity).
    String candidateTitle(Map<String, dynamic> task) {
      for (final ws in session.workspaces) {
        if (task['workspacePath'] != null &&
            ws['workspacePath'] == task['workspacePath']) {
          return workspaceTitle(ws);
        }
      }
      return workspaceTitle(task);
    }

    var chosen = shownIndex;
    var deleteCopies = false;
    final result = await showDialog<(int, bool)>(
      context: context,
      useRootNavigator: false,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) => AlertDialog(
          title: Text(tr(dialogCtx, 'tasks.correctHome.title')),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                RadioGroup<int>(
                  groupValue: chosen,
                  onChanged: (v) =>
                      setDialogState(() => chosen = v ?? chosen),
                  child: Column(
                    children: [
                      for (var i = 0; i < candidates.length; i++)
                        RadioListTile<int>(
                          value: i,
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 8),
                          title: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  candidateTitle(candidates[i]),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (i == shownIndex)
                                Text(
                                  tr(dialogCtx, 'tasks.correctHome.current'),
                                  style: ZType.caption
                                      .copyWith(color: ZInk.faint(dialogCtx)),
                                ),
                            ],
                          ),
                          subtitle: Text(
                            _copySubtitle(dialogCtx, candidates[i]),
                            style: ZType.caption
                                .copyWith(color: ZInk.faint(dialogCtx)),
                          ),
                        ),
                    ],
                  ),
                ),
                CheckboxListTile(
                  dense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                  value: deleteCopies,
                  onChanged: (v) =>
                      setDialogState(() => deleteCopies = v ?? false),
                  title: Text(
                    tr(dialogCtx, 'tasks.correctHome.deleteCopies'),
                    style: ZType.sub.copyWith(color: ZInk.faint(dialogCtx)),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: Text(tr(dialogCtx, 'common.cancel')),
            ),
            FilledButton(
              // Danger style once the destructive option is on (the delete
              // dialog's recipe): copy deletion cannot be recovered.
              style: deleteCopies
                  ? FilledButton.styleFrom(
                      backgroundColor: Theme.of(dialogCtx).colorScheme.error,
                    )
                  : null,
              onPressed: () =>
                  Navigator.of(dialogCtx).pop((chosen, deleteCopies)),
              child: Text(tr(dialogCtx, 'common.save')),
            ),
          ],
        ),
      ),
    );
    if (result == null) return;
    await _runOp(() async {
      await session.correctTaskHome(
        entry.sessionId,
        candidates[result.$1],
        deleteOtherCopies: result.$2,
      );
      await _reloadTasks(session);
    });
  }

  /// Whether two relay task maps address the SAME registry copy — the
  /// (workspacePath, workspaceIdentity) pair the mutation scope triple
  /// uses. Field equality, never `identical`: the overview rebuilds every
  /// relay map on each landing, so the dialog's picked instance can be
  /// stale by confirm time (check P1-1).
  static bool _sameRelayCopy(Map<String, dynamic> a, Map<String, dynamic> b) =>
      '${a['workspacePath'] ?? ''}' == '${b['workspacePath'] ?? ''}' &&
      '${a['workspaceIdentity'] ?? ''}' == '${b['workspaceIdentity'] ?? ''}';

  /// One correction-candidate line's subtitle: the list rows' own
  /// formatters — the phase-pill vocabulary (mapped off displayStatus) +
  /// the compact relative time.
  String _copySubtitle(BuildContext ctx, Map<String, dynamic> task) {
    final e = SessionEntry.fromRelayTask(task);
    return '${_phaseVisual(e.phase).$1}'
        ' · ${relativeTimeShort(ctx, e.lastActivityAt)}';
  }

  /// Task-rename flow (inline on web; modal here) — placeholder
  /// 「任务名称」.
  Future<void> _renameTaskDialog(
    DeviceSession session,
    SessionEntry entry,
  ) async {
    final controller = TextEditingController(text: entry.title);
    final title = await showDialog<String>(
      context: context,
      useRootNavigator: false,
      builder: (dialogCtx) => AlertDialog(
        title: Text(tr(dialogCtx, 'tasks.action.rename')),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(
            hintText: tr(dialogCtx, 'tasks.renamePlaceholder'),
          ),
          onSubmitted: (v) => Navigator.of(dialogCtx).pop(v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: Text(tr(dialogCtx, 'common.cancel')),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(dialogCtx).pop(controller.text.trim()),
            child: Text(tr(dialogCtx, 'common.save')),
          ),
        ],
      ),
    );
    if (title == null || title.isEmpty || title == entry.title) return;
    await _runOp(() async {
      await session.renameTask(entry.sessionId, title);
      await _reloadTasks(session);
    });
  }

  /// Delete confirmation:
  /// 「删除这个任务？…会从当前工作区移除，现有记录无法恢复。」
  ///
  /// C1 (10-05) routing: a draft row (sessions-only, no registry anchor)
  /// goes straight to the V4 session command — the task mutation can never
  /// resolve it (research-emulator.md A-1/A-2). Registered rows keep
  /// deleteTask, with ONE fallback to the session command when the registry
  /// resolve comes back empty at delete time (the draft-materialize edge,
  /// design D4). The draft verdict is re-read at delete time, not carried
  /// over from the sheet — the directory can change while the dialog is up.
  ///
  /// Archived rows (≥3.17.1) take the three-phase permanent delete
  /// (design 11-11): preview → confirmed execute. Below 3.17.1 the archived
  /// bit still routes to deleteTask, exactly as before.
  Future<void> _deleteTaskDialog(
    DeviceSession session,
    SessionEntry entry,
  ) async {
    final title = entry.title.trim().isEmpty
        ? tr(context, 'tasks.untitled')
        : entry.title;
    final viaArchivedDelete =
        entry.raw['archived'] == true && session.capabilities.archivedDelete;
    if (viaArchivedDelete) {
      await _archivedDeleteDialog(session, entry, title);
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogCtx) => AlertDialog(
        title: Text(tr(dialogCtx, 'tasks.action.deleteTitle')),
        content: Text(trP(dialogCtx, 'tasks.action.deleteDesc', [title])),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: Text(tr(dialogCtx, 'common.cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogCtx).colorScheme.error,
            ),
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: Text(tr(dialogCtx, 'tasks.action.delete')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final isDraft =
        session.taskDirectory.sessionOnlyIds.contains(entry.sessionId);
    // Archived rows route through the restricted 3.17.1 delete (the official
    // web's archive view does the same — delete-archived kind); the desktop
    // refuses live rows there, so only the archived bit decides.
    await _runOp(() async {
      if (isDraft) {
        await session.deleteSession(entry.sessionId);
      } else {
        try {
          await session.deleteTask(entry.sessionId);
        } catch (e) {
          if (!isTaskResolveFailure(e)) rethrow;
          await session.deleteSession(entry.sessionId);
        }
      }
      await _reloadTasks(session);
      if (_paneSessionId == entry.sessionId) {
        setState(() {
          _paneSessionId = null;
          _paneTitle = null;
        });
      }
    });
  }

  /// Three-phase permanent delete of one archived row (design 11-11 §4).
  ///
  /// ONE dialog, two states (official shape: prepare/update in place, no
  /// second window): it opens in the checking state (confirmation disabled,
  /// `archives.checking`), the preview runs behind it, then it flips to the
  /// confirmation state. A blocked preview closes the dialog into the
  /// official `archives.reason.*` toast instead of ever letting the user
  /// confirm a doomed delete. An unknown-method reply degrades to the
  /// pre-3.18.0 [deleteArchived] path — same dialog and copy as before.
  Future<void> _archivedDeleteDialog(
    DeviceSession session,
    SessionEntry entry,
    String title,
  ) async {
    final outcome = await showDialog<_ArchivedDeleteOutcome>(
      context: context,
      useRootNavigator: false,
      builder: (_) => _ArchivedDeleteDialog(
        session: session,
        taskId: entry.sessionId,
        title: title,
      ),
    );
    if (!mounted || outcome == null) return;
    switch (outcome) {
      case _ArchivedDeleteDegraded():
        await _deleteArchivedLegacy(session, entry, title);
      case _ArchivedDeleteBlocked(:final reason):
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(_archiveFailureCopy(context, 'blocked', reason)),
          ),
        );
      case _ArchivedDeleteConfirmed(:final preview):
        await _executeArchivedDelete(session, entry, preview);
    }
  }

  /// Execute step of the three-phase delete: only `status == "deleted"`
  /// counts as success; blocked/incomplete surface the reason toast. The
  /// right pane clears when a DELETED id (cascade included) is what it shows.
  Future<void> _executeArchivedDelete(
    DeviceSession session,
    SessionEntry entry,
    ArchivalDeletionPreview preview,
  ) {
    final deletedIds = <String>{};
    return _runOp(() async {
      final ArchivalDeletionResult res;
      try {
        res = await session.executeArchiveDeletion(preview, entry.sessionId);
      } on ArchivalPreviewUnavailable {
        // Both methods ship together on 3.18.0; a degrade here is a
        // cross-version race at worst. Count it as this task's failure and
        // stop — never re-fall-back to the batch/legacy delete.
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr(context, 'tasks.archive.incomplete'))),
        );
        return;
      }
      if (res.status == 'deleted') {
        deletedIds.addAll(res.sessionIds);
      } else {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(_archiveFailureCopy(context, res.status, res.reason)),
          ),
        );
      }
      await _reloadTasks(session);
      if (deletedIds.contains(_paneSessionId)) {
        setState(() {
          _paneSessionId = null;
          _paneTitle = null;
        });
      }
    });
  }

  /// Pre-3.18.0 archived-row delete: confirmation dialog + `deleteArchived`
  /// (unchanged behavior — the degrade path).
  Future<void> _deleteArchivedLegacy(
    DeviceSession session,
    SessionEntry entry,
    String title,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (dialogCtx) => AlertDialog(
        title: Text(tr(dialogCtx, 'tasks.action.deleteTitle')),
        content: Text(trP(dialogCtx, 'tasks.action.deleteDesc', [title])),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: Text(tr(dialogCtx, 'common.cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogCtx).colorScheme.error,
            ),
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: Text(tr(dialogCtx, 'tasks.action.delete')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _runOp(() async {
      final res = await session.deleteArchived(entry.sessionId);
      if (res == null) {
        // The row changed underneath (unarchived / deleted elsewhere):
        // nothing was deleted — surface the skip and refresh so the row's
        // true state replaces the stale archived bit.
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(tr(context, 'tasks.archive.deleteSkipped')),
          ),
        );
        await _reloadTasks(session);
        return;
      }
      await _reloadTasks(session);
      if (_paneSessionId == entry.sessionId) {
        setState(() {
          _paneSessionId = null;
          _paneTitle = null;
        });
      }
    });
  }

  /// Opens a task chat. On ≥768px the chat lands in the right pane (the
  /// native connection STAYS live — one sid, one terminal, and we are it);
  /// on phones it pushes the full-screen page. Falls back to the WebView
  /// deep link when no protocol session exists.
  Future<void> _openChat({
    String? sessionId,
    required String title,
    String? initialComposerText,
    bool pinned = false,
  }) async {
    final session = _session;
    if (session == null || session.status == DeviceStatus.disconnected) {
      await _openRemote(targetSessionId: sessionId, targetTitle: title);
      return;
    }
    await widget.store.touch(widget.device.id);
    if (!mounted) return;
    if (MediaQuery.sizeOf(context).width >= kDualPaneBreakpoint) {
      setState(() {
        _paneSessionId = sessionId;
        _paneTitle = title;
        _paneInitialComposerText = initialComposerText;
        _panePinned = pinned;
        _paneDraftWorkspacePath =
            sessionId == null ? session.workspacePath : null;
      });
      return;
    }
    await Navigator.of(context).push(
      zRoute(
        (_) => ChatPage(
          host: session,
          sessionId: sessionId,
          title: title,
          theme: widget.theme,
          initialComposerText: initialComposerText,
          initialPinned: pinned,
          draftWorkspacePath: sessionId == null ? session.workspacePath : null,
          workspaceLabel: session.activeWorkspace != null
              ? workspaceTitle(session.activeWorkspace!)
              : null,
          onOpenUsage: () => _openUsage(session),
          offPeakHost: session,
          onOpenOffPeak: () => _openOffPeak(session),
        ),
      ),
    );
  }

  /// WebView fallback (overflow menu): suspend the native connection, open
  /// the remote page deep-linked to a session, resume ~1s after it pops.
  ///
  /// B-01: the suspend wait is visible ([_handoverBusy] drives the banner
  /// progress and swallows re-entry) and a failed suspend only toasts — the
  /// push is skipped so a WebView that cannot pair never opens.
  Future<void> _openRemote({
    String? targetSessionId,
    String? targetTitle,
  }) async {
    if (_handoverBusy) return;
    var ready = false;
    setState(() => _handoverBusy = true);
    try {
      await widget.store.touch(widget.device.id);
      await widget.hub.suspend(widget.device.id);
      ready = true;
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr(context, 'remote.handoverFailed'))),
        );
      }
    } finally {
      if (mounted) setState(() => _handoverBusy = false);
    }
    if (!ready || !mounted) return;
    await Navigator.of(context).push(
      zRoute(
        (_) => RemotePage(
          device: widget.device,
          targetSessionId: targetSessionId,
          targetTitle: targetTitle,
        ),
      ),
    );
    widget.hub.scheduleResume(widget.device);
  }

  /// Header refresh entry: reload when a session exists, otherwise nudge the
  /// hub to open one. On mobile it runs from the overflow menu (variant A).
  void _refreshTasks() {
    final s = _session;
    if (s != null) {
      _reloadTasks(s);
    } else {
      widget.hub.ensure(widget.device);
    }
  }

  /// Unified reload entry: every [DeviceSession.reloadTasks] call on this
  /// page goes through here so the replace window (the RPC round-trip)
  /// flips [_reloading] in and out — the list bodies key their
  /// IgnorePointer off it. Also drops the per-task token-usage futures: a
  /// refresh must re-issue the query (a running task's numbers grow, and a
  /// first-fetch miss deserves another chance) instead of pinning the
  /// first answer for the page's lifetime.
  Future<void> _reloadTasks(DeviceSession session) async {
    _tokenUsage.clear();
    setState(() => _reloading = true);
    try {
      await session.reloadTasks();
    } finally {
      if (mounted) setState(() => _reloading = false);
    }
  }

  /// Kicked-banner takeover (R2/R3): the terminal kicked state only clears
  /// through the full manual reconnect (suspend + connect) — a list reload
  /// would leave the link down. Reuses the replace window so a second tap is
  /// swallowed; the success toast is shown once, only after the link is back
  /// up (`connected` and no longer kicked). Failures keep the banner.
  Future<void> _takeoverTasks(DeviceSession session) async {
    if (_reloading) return;
    setState(() => _reloading = true);
    try {
      await session.reconnect();
    } catch (_) {
      // The banner stays; the takeover toast is reserved for success.
    } finally {
      if (mounted) setState(() => _reloading = false);
    }
    if (!mounted) return;
    if (session.status == DeviceStatus.connected && !session.kicked) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr(context, 'status.tookOver'))),
      );
    }
  }

  Future<void> _runOp(Future<void> Function() op) async {
    // Read the locale before the async gap: [businessErrorCopy] takes the
    // UiSettings locale tag, and must not receive a BuildContext.
    final locale = UiSettingsProvider.of(context)?.locale ?? 'zh-CN';
    try {
      await op();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            // A suspended deleteSession is still owned by the ledger: the
            // entry keeps its tasks.opFailed prefix but announces the
            // pending confirmation, never the raw sentinel (task 11-13).
            e is CommandSuspendedException
                ? trP(context, 'tasks.opFailed', [
                    tr(context, 'chat.suspend.pending'),
                  ])
                // Same humanized-error chain as chat's _run: classify the
                // raw message (resolve-failure / busy) before falling back
                // to the generic prefix.
                : businessErrorCopy('$e', locale) ??
                      trP(context, 'tasks.opFailed', ['$e']),
          ),
        ),
      );
    }
  }

  void _onMenu(String v) {
    final session = _session;
    switch (v) {
      case 'refresh':
        _refreshTasks();
      case 'collapseAll':
        _collapseAllWorkspaces(session);
      case 'archive':
        setState(() => _showArchived = !_showArchived);
      case 'deskSet':
        if (session == null) return;
        Navigator.of(context).push(zRoute(
          (_) => DesktopSettingsPage(session: session),
        ));
      case 'defaults':
        if (session == null) return;
        Navigator.of(context).push(zRoute(
          (_) => NewTaskDefaultsPage(session: session),
        ));
      case 'usage':
        if (session == null) return;
        Navigator.of(context).push(
          zRoute((_) => DeviceUsagePage(session: session)),
        );
      case 'providers':
        if (session == null) return;
        Navigator.of(context).push(
          zRoute(
            (_) => ModelProvidersPage(session: session),
          ),
        );
      case 'automations':
        Navigator.of(context).push(
          zRoute(
            (_) => AutomationsPage(
              store: widget.store,
              hub: widget.hub,
              initialDeviceId: widget.device.id,
            ),
          ),
        );
      case 'offPeak':
        Navigator.of(context).push(
          zRoute(
            (_) => OffPeakPage(
              store: widget.store,
              hub: widget.hub,
              device: widget.device,
            ),
          ),
        );
      case 'extensions':
        if (session == null) return;
        Navigator.of(context).push(zRoute(
          (_) => ExtensionPanelsPage(
            host: session,
            deviceLabel: deviceDisplayName(context, widget.device.label),
          ),
        ));
      case 'web':
        _openRemote();
    }
  }

  Widget _fallback(BuildContext context, DeviceSession? session) {
    final connecting =
        session != null &&
        session.status != DeviceStatus.error &&
        session.status != DeviceStatus.disconnected &&
        (session.status == DeviceStatus.connecting || session.openingWorkspace);
    if (connecting) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 48),
        child: Center(
          child: Column(
            children: [
              const CircularProgressIndicator(strokeWidth: 2),
              const SizedBox(height: 16),
              Text(
                tr(context, 'tasks.loading'),
                style: ZType.body.copyWith(color: ZInk.faint(context)),
              ),
            ],
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 8),
      child: Center(
        child: Column(
          children: [
            Icon(ZSymbols.cloud_off, size: 44, color: ZInk.ghost(context)),
            const SizedBox(height: 16),
            Text(
              tr(context, 'tasks.fallback.title'),
              style: ZType.heading.copyWith(color: ZInk.solid(context)),
            ),
            const SizedBox(height: 8),
            Text(
              _errorCopy(context, session),
              textAlign: TextAlign.center,
              maxLines: 5,
              overflow: TextOverflow.ellipsis,
              style: ZType.body.copyWith(color: ZInk.faint(context)),
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: () => _openRemote(),
              child: Text(tr(context, 'tasks.openWeb')),
            ),
          ],
        ),
      ),
    );
  }

  (String, Color) _phaseVisual(String phase) {
    switch (phase) {
      case 'running':
        return (tr(context, 'phase.running'), ZInk.accent(context));
      case 'prewarming':
        return (tr(context, 'phase.prewarming'), ZInk.accentBright(context));
      case 'completedSuccess':
        return (tr(context, 'phase.completedSuccess'), ZColors.success);
      case 'completedInterrupted':
        return (tr(context, 'phase.completedInterrupted'), ZColors.neutral500);
      case 'error':
        return (tr(context, 'phase.error'), ZColors.danger);
      case 'draft':
        return (tr(context, 'phase.draft'), ZColors.neutral400);
      case 'idle':
        return (tr(context, 'phase.idle'), ZColors.neutral400);
      default:
        if (phase.toLowerCase().contains('pause')) {
          return (tr(context, 'phase.paused'), ZColors.neutral500);
        }
        return (phase, ZColors.neutral400);
    }
  }
}

/// 连接是否正常到不必显示顶部状态卡：AppBar 的绿色副标题已经说明在线，
/// 列表里只留分区标题行。条件与原连接卡的在线判断一致。
bool _bannerOnline(DeviceSession? session) =>
    session != null &&
    session.status == DeviceStatus.connected &&
    !session.kicked &&
    // 掉线重连时 status 仍是 connected，进行中的阶段要压过它。
    session.connectionStage == null &&
    (session.error?.isEmpty ?? true) &&
    _keepsBannerOnline(session.lastWorkspaceOpenFailure);

/// 类型化的工作区打开失败是否仍让链路保持在线（AppBar 副标题显示在线，
/// 列表顶部不放降级卡）。冷启动的按工作区运行时属于工作区级信息，已由
/// 工作区卡片的「休眠」标记承担（design 11-17-cold-workspace-badge §4），
/// 不能因此把链路降级并提供设备级重试 / 网页兜底。其余类型化失败
/// （传输 / 窗口门 / 模型服务未就绪）保留降级卡。
bool _keepsBannerOnline(WorkspaceOpenResult? failure) =>
    failure == null || failure is WorkspaceOpenRuntimeNotRunning;

/// Whether the session carries a cold-runtime failure whose copy the
/// workspace card's 「休眠」 marker already owns. Evidence-based on purpose
/// (PRD 11-17 P2: the P0 dedupe predicate is bound to the failure field,
/// not to banner visibility), so it keeps suppressing the duplicate toast
/// after the banner stopped showing cold copy. The kicked / stage /
/// connecting guards mirror the banner's branch order, and a null app-error
/// reason keeps a link-level failure from being papered over by workspace
/// copy.
bool _coldRuntimeExplainedByCard(DeviceSession? session) =>
    session != null &&
    session.failureReason == null &&
    session.lastWorkspaceOpenFailure is WorkspaceOpenRuntimeNotRunning &&
    !session.kicked &&
    session.connectionStage == null &&
    session.status != DeviceStatus.connecting;

/// Same evidence rule for the provider-not-ready dead end: the desktop has
/// no usable model provider, so the runtime cannot start until it is
/// configured there. The banner explains that instead of the runtime copy.
bool _showsProviderNotReadyBanner(DeviceSession? session) =>
    session != null &&
    session.failureReason == null &&
    session.lastWorkspaceOpenFailure is WorkspaceOpenProviderNotReady &&
    !session.kicked &&
    session.connectionStage == null &&
    session.status != DeviceStatus.connecting;

/// Degraded-link copy. First available source wins: the app-error reason
/// (`remote.failure.*`) → the typed workspace-open failure → the raw
/// session error text → the generic fallback body.
String _errorCopy(BuildContext context, DeviceSession? session) {
  final reason = session?.failureReason;
  if (reason != null) {
    final localized = tr(context, 'remote.failure.$reason');
    if (localized != 'remote.failure.$reason') return localized;
  }
  final failure = session?.lastWorkspaceOpenFailure;
  switch (failure) {
    case WorkspaceOpenRuntimeNotRunning():
      return tr(context, 'tasks.agentRuntimeNotRunning');
    case WorkspaceOpenProviderNotReady():
      return tr(context, 'tasks.providerNotReady');
    case WorkspaceOpenUnreachable():
      return tr(context, 'tasks.workspaceUnreachable');
    case WorkspaceOpenTransportFailure(:final error):
      return '$error';
    case WorkspaceOpenOpened():
    case WorkspaceOpenAborted():
    case null:
      return session?.error ?? tr(context, 'tasks.fallback.body');
  }
}

/// Thin indeterminate bar over the pointer-dead replace window (B-02): the
/// same 2dp shape the composer's upload bar uses, on the shared progress
/// tokens.
class _ReloadBar extends StatelessWidget {
  const _ReloadBar();

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 2,
      child: LinearProgressIndicator(
        minHeight: 2,
        backgroundColor: ZInk.barTrack(context),
        valueColor: AlwaysStoppedAnimation(ZInk.usageBlue(context)),
      ),
    );
  }
}

/// 列表顶部的连接状态卡（移动布局）。
/// 只在连接异常时由 `_listBody` 放入；连接正常时 AppBar 的绿色副标题
/// 已经承担状态说明，这里不再出现卡片。
class _ConnectionBanner extends StatelessWidget {
  final DeviceSession? session;

  /// WebView handover in flight (B-01): the fallback button reports the wait
  /// instead of accepting a second tap.
  final bool handoverBusy;

  /// Retry rides the page's unified reload entry (token-cache drop +
  /// replace window), not a bare `session.reloadTasks()`.
  final Future<void> Function() onRetry;
  final Future<void> Function() onWeb;

  /// Kicked branch (R2): the primary button runs the full manual takeover
  /// (suspend + reconnect) instead of a list refresh, and reports the
  /// replace window through [busy] while it runs.
  final bool busy;
  final Future<void> Function() onTakeover;

  const _ConnectionBanner({
    required this.session,
    required this.handoverBusy,
    required this.onRetry,
    required this.onWeb,
    required this.busy,
    required this.onTakeover,
  });

  /// Failure-state copy: the app-error/close-code reason (the same
  /// localized text the web page shows), else the typed open failure, else
  /// the raw session error — see [_errorCopy].
  static String _failureBody(BuildContext context, DeviceSession s) =>
      _errorCopy(context, s);

  @override
  Widget build(BuildContext context) => _degradedCard(context);

  Widget _degradedCard(BuildContext context) {
    final s = session;
    String title;
    String body;
    IconData icon;
    Color color;
    if (s == null) {
      title = tr(context, 'status.offline');
      body = tr(context, 'tasks.banner.nativeOff');
      icon = ZSymbols.cloud_off;
      color = ZColors.neutral400;
    } else if (s.kicked) {
      title = tr(context, 'status.kicked');
      body = tr(context, 'tasks.banner.kicked');
      icon = ZSymbols.phonelink_erase;
      color = ZInk.dangerTone(context);
    } else if (s.connectionStage != null) {
      // B-03/V4: the stage wins over the coarse status — the production shapes
      // of the three stages do NOT sit on `status == connecting` (a drop
      // redial keeps `connected`, a forced rebuild suspends to `disconnected`),
      // so gating on that status hid every one of them. `kicked` above stays
      // first: the terminal state must never be papered over by a stage.
      final stage = s.connectionStage;
      title = tr(context, 'status.stage.$stage');
      body = tr(context, 'status.stage.$stage.body');
      icon = ZSymbols.sync;
      color = ZInk.accentBright(context);
    } else if (s.status == DeviceStatus.connecting) {
      title = tr(context, 'status.connecting');
      body = tr(context, 'tasks.banner.connecting');
      icon = ZSymbols.sync;
      color = ZInk.accentBright(context);
    } else {
      // 模型服务未就绪是设备级死路（桌面端配置好之前任何运行时都起不来）；
      // 冷启动运行时不会走到这张卡：[_keepsBannerOnline] 让链路保持在线，
      // 列表顶部不放卡，工作区卡片承担「休眠」标记。
      final provider = _showsProviderNotReadyBanner(s);
      title = tr(
        context,
        provider
            ? 'tasks.banner.providerNotReadyTitle'
            : 'tasks.fallback.title',
      );
      body = provider
          ? tr(context, 'tasks.banner.providerNotReadyBody')
          : _failureBody(context, s);
      icon = ZSymbols.cloud_off;
      color = ZInk.dangerTone(context);
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(ZSpacing.card),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 18, color: color),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: ZType.body.copyWith(
                      fontWeight: FontWeight.w600,
                      color: ZInk.solid(context),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    body,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: ZType.sub.copyWith(color: ZInk.faint(context)),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Flexible(
                        child: FilledButton.tonal(
                          // The kicked terminal state only clears through the
                          // full manual takeover (suspend + reconnect); every
                          // other branch keeps the list-refresh retry.
                          onPressed: s?.kicked == true
                              ? (busy ? null : onTakeover)
                              : onRetry,
                          child: Text(
                            tr(
                              context,
                              s?.kicked == true
                                  ? 'tasks.banner.reconnect'
                                  : 'tasks.retry',
                            ),
                            style: ZType.sub,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: TextButton(
                          // B-01: the handover suspends the link first; the
                          // button reports that wait and refuses re-entry.
                          onPressed: handoverBusy ? null : onWeb,
                          child: handoverBusy
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2),
                                )
                              : Text(
                                  tr(context, 'tasks.openWeb'),
                                  style: ZType.sub,
                                ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Copy for a non-deleted outcome — ONE fallback function shared by the
/// preview `blockedReason` (six-value enum) and the execute `reason` (free
/// string). Unknown or null values fall back to `unavailable` for blocked
/// outcomes; incomplete outcomes take the official `archives.incomplete`
/// retry copy regardless of the free-form reason (design 11-11 §4).
String _archiveFailureCopy(
  BuildContext context,
  String status,
  String? reason,
) {
  if (status == 'incomplete') {
    return tr(context, 'tasks.archive.incomplete');
  }
  const known = {
    'running',
    'in-use',
    'not-found',
    'not-archived',
    'changed',
    'unavailable',
  };
  final key = known.contains(reason) ? reason! : 'unavailable';
  return tr(context, 'tasks.archive.reason.$key');
}

/// Outcome of [_ArchivedDeleteDialog.show]: the dialog either confirmed with
/// a preview, found the delete blocked, or discovered the desktop lacks the
/// controller methods (degrade).
sealed class _ArchivedDeleteOutcome {
  const _ArchivedDeleteOutcome();
}

class _ArchivedDeleteConfirmed extends _ArchivedDeleteOutcome {
  const _ArchivedDeleteConfirmed(this.preview);
  final ArchivalDeletionPreview preview;
}

class _ArchivedDeleteBlocked extends _ArchivedDeleteOutcome {
  const _ArchivedDeleteBlocked(this.reason);

  /// `blockedReason`, already trimmed to the six-value enum by the desktop.
  final String? reason;
}

class _ArchivedDeleteDegraded extends _ArchivedDeleteOutcome {
  const _ArchivedDeleteDegraded();
}

/// One archived-row permanent-delete dialog that evolves in place (design
/// 11-11 §4): the checking state is the dialog itself, preview runs while it
/// is up, and the content flips to the confirmation state when the answer
/// lands. Popping the dialog while checking abandons the operation — the
/// preview result is discarded and no execute runs.
class _ArchivedDeleteDialog extends StatefulWidget {
  const _ArchivedDeleteDialog({
    required this.session,
    required this.taskId,
    required this.title,
  });

  final DeviceSession session;
  final String taskId;
  final String title;

  @override
  State<_ArchivedDeleteDialog> createState() => _ArchivedDeleteDialogState();
}

class _ArchivedDeleteDialogState extends State<_ArchivedDeleteDialog> {
  ArchivalDeletionPreview? _preview;

  @override
  void initState() {
    super.initState();
    unawaited(_runPreview());
  }

  Future<void> _runPreview() async {
    try {
      final preview =
          await widget.session.previewArchiveDeletion(widget.taskId);
      if (!mounted) return;
      if (preview.blockedReason != null) {
        Navigator.of(context)
            .pop(_ArchivedDeleteBlocked(preview.blockedReason));
        return;
      }
      setState(() => _preview = preview);
    } on ArchivalPreviewUnavailable {
      if (!mounted) return;
      Navigator.of(context).pop(const _ArchivedDeleteDegraded());
    } catch (e) {
      if (!mounted) return;
      Navigator.of(context).pop();
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger?.showSnackBar(
        SnackBar(
          // The controller's session-data.unavailable refusal maps to the
          // official archives.reason.unavailable copy (design 11-11 §2 —
          // the legacy soft-delete path must NOT take over); every other
          // failure keeps the generic degraded-link chain.
          content: Text(
            isArchiveDeletionUnavailableError(e)
                ? _archiveFailureCopy(context, 'blocked', null)
                : _errorCopy(context, widget.session),
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final preview = _preview;
    if (preview == null) {
      // Checking state: the dialog is already up, the confirmation cannot be
      // pressed yet (official archives.checking).
      return AlertDialog(
        title: Text(tr(context, 'tasks.action.deleteTitle')),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(trP(context, 'tasks.archive.checking', ['1', '1'])),
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(tr(context, 'common.cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: null,
            child: Text(tr(context, 'tasks.action.delete')),
          ),
        ],
      );
    }
    final children = preview.sessionIds.length - 1;
    return AlertDialog(
      title: Text(tr(context, 'tasks.action.deleteTitle')),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(trP(
              context,
              'tasks.archive.deleteItem',
              // $0/$1/$2 = title / children / files (official order).
              [widget.title, '$children', '${preview.deletedFiles}'],
            )),
            if (preview.incomplete) ...[
              const SizedBox(height: 8),
              Text(tr(context, 'tasks.archive.incomplete')),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(tr(context, 'common.cancel')),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
          onPressed: () =>
              Navigator.of(context).pop(_ArchivedDeleteConfirmed(preview)),
          child: Text(tr(context, 'tasks.action.delete')),
        ),
      ],
    );
  }
}

/// Phase of [_ArchiveClearDialog] (design 11-24 §4.1): precheck progress →
/// three-section confirmation → strictly serial execute → result summary.
enum _ArchiveClearPhase { checking, confirming, running, result }

/// One result line of the execute phase (design §4.3): the task title plus
/// whether the row succeeded, was skipped, or failed.
enum _ArchiveClearRowStatus { deleted, skipped, failed }

/// One dialog for「全部删除」that prechecks every taskId in place, shows the
/// three-section confirmation, then executes one by one (design 11-24 §4).
///
/// - Popping while checking abandons the operation (no execute runs).
/// - All-blocked preview still shows confirmation with a disabled confirm
///   button (nothing is deleted, the result phase is not entered).
/// - Every execute outcome is recorded and the loop never stops; `onExecuted`
///   runs before the result phase so the page reloads behind the summary.
/// - The dialog returns `true` ONLY when the precheck discovered the desktop
///   lacks the permanent-delete pair: the page then falls back to the legacy
///   batch flow.
class _ArchiveClearDialog extends StatefulWidget {
  const _ArchiveClearDialog({
    required this.session,
    required this.taskIds,
    required this.titles,
    required this.onExecuted,
  });

  final DeviceSession session;
  final List<String> taskIds;
  final Map<String, String> titles;
  final Future<void> Function(Set<String> deletedIds) onExecuted;

  @override
  State<_ArchiveClearDialog> createState() => _ArchiveClearDialogState();
}

class _ArchiveClearDialogState extends State<_ArchiveClearDialog> {
  static const int _batchSize = 5;

  _ArchiveClearPhase _phase = _ArchiveClearPhase.checking;

  /// taskId → precheck result, filled in input order as batches complete.
  final Map<String, ArchivalPrecheckResult> _results = {};

  /// taskId → preview for the tasks that passed the precheck (deletable).
  final Map<String, ArchivalDeletionPreview> _previews = {};

  final Set<String> _skippedIds = {};
  final Set<String> _deletedIds = {};

  /// Rows whose precheck itself failed (`error.code`): counted as FAILED in
  /// the summary (design §4.4 — blocked rows count as skipped).
  final Set<String> _precheckFailedIds = {};

  /// Result-phase detail lines, in execute order.
  final List<(String, _ArchiveClearRowStatus, String?)> _details = [];

  int _checked = 0;
  int _failed = 0;
  int _ok = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_runPreview());
  }

  String _titleOf(String taskId) =>
      widget.titles[taskId] ?? tr(context, 'tasks.untitled');

  /// Child-session count of one delete line: `sessionIds` minus the root,
  /// never negative (design §4.2).
  int _childSessionCount(List<String> sessionIds) =>
      sessionIds.isEmpty ? 0 : sessionIds.length - 1;

  Future<void> _runPreview() async {
    for (var start = 0; start < widget.taskIds.length; start += _batchSize) {
      if (!mounted) return;
      final end = (start + _batchSize < widget.taskIds.length)
          ? start + _batchSize
          : widget.taskIds.length;
      final batch = widget.taskIds.sublist(start, end);
      final List<ArchivalPrecheckResult> results;
      try {
        results = await widget.session.previewArchiveDeletionBatch(
          batch,
          isCancelled: () => !mounted,
        );
      } on ArchivalPreviewUnavailable {
        // Desktop lacks the single method too — the whole flow degrades.
        if (!mounted) return;
        Navigator.of(context).pop(true);
        return;
      }
      // A cancelled batch returns a prefix shorter than the input; the dialog
      // was popped, so drop it.
      if (!mounted || results.length != batch.length) return;
      for (var i = 0; i < batch.length; i++) {
        _results[batch[i]] = results[i];
      }
      _checked += batch.length;
      setState(() {});
    }
    if (!mounted) return;
    for (final id in widget.taskIds) {
      final result = _results[id];
      final preview = result?.preview;
      if (preview != null && preview.blockedReason == null) {
        _previews[id] = preview;
        continue;
      }
      // Two distinct「本次无法删除」kinds (design §4.4): a blocked preview
      // counts as SKIPPED, a precheck error as FAILED.
      if (preview != null) {
        _skippedIds.add(id);
      } else {
        _precheckFailedIds.add(id);
      }
    }
    setState(() => _phase = _ArchiveClearPhase.confirming);
  }

  Future<void> _runExecute() async {
    setState(() => _phase = _ArchiveClearPhase.running);
    for (final id in _previews.keys.toList()) {
      if (!mounted) return;
      try {
        final res =
            await widget.session.executeArchiveDeletion(_previews[id]!, id);
        if (!mounted) return;
        switch (res.status) {
          case 'deleted':
            _ok++;
            _deletedIds.addAll(res.sessionIds);
            _details.add((
              id,
              _ArchiveClearRowStatus.deleted,
              '${res.retainedArtifacts}',
            ));
          case 'blocked':
            _skippedIds.add(id);
            _details.add((id, _ArchiveClearRowStatus.skipped, res.reason));
          default:
            _failed++;
            _details.add((id, _ArchiveClearRowStatus.failed, null));
        }
      } catch (_) {
        // Every outcome is per-row data: never stop the loop.
        if (!mounted) return;
        _failed++;
        _details.add((id, _ArchiveClearRowStatus.failed, null));
      }
      setState(() {});
    }
    if (!mounted) return;
    await widget.onExecuted(_deletedIds);
    if (!mounted) return;
    setState(() => _phase = _ArchiveClearPhase.result);
  }

  @override
  Widget build(BuildContext context) {
    if (_phase == _ArchiveClearPhase.result) {
      // Result phase: summary line + one detail row per executed task
      // (design §4.4; no title, the official dialog starts at the summary).
      return AlertDialog(
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 8, 4, 14),
                child: Text(
                  trP(context, 'tasks.archive.result', [
                    '$_ok',
                    '${_failed + _precheckFailedIds.length}',
                    '${_skippedIds.length}',
                  ]),
                  style: ZType.bodyStrong,
                ),
              ),
              for (final (id, status, extra) in _details)
                _archiveClearResultRow(
                  context,
                  _titleOf(id),
                  status,
                  extra,
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(tr(context, 'common.close')),
          ),
        ],
      );
    }

    if (_phase == _ArchiveClearPhase.checking) {
      // Checking: EVERY taskId gets checked before the user can confirm;
      // popping abandons the whole operation (design §4.1).
      return AlertDialog(
        title: Text(trP(
          context,
          'tasks.archive.permDeleteTitle',
          ['${widget.taskIds.length}'],
        )),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(trP(
                context,
                'tasks.archive.checking',
                ['$_checked', '${widget.taskIds.length}'],
              )),
              const SizedBox(height: 4),
              Text(
                tr(context, 'tasks.archive.checkingDescription'),
                style: ZType.sub.copyWith(color: ZInk.soft(context)),
              ),
              const SizedBox(height: 12),
              LinearProgressIndicator(
                value: widget.taskIds.isEmpty
                    ? 0
                    : _checked / widget.taskIds.length,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(tr(context, 'common.cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: null,
            child: Text(tr(context, 'tasks.archive.checkingShort')),
          ),
        ],
      );
    }

    // Confirmation / running: same three-section list stays visible; only the
    // actions change. Running (and PopScope) forbid closing mid-execute.
    return PopScope<Object?>(
      canPop: _phase != _ArchiveClearPhase.running,
      child: AlertDialog(
        title: Text(trP(
          context,
          'tasks.archive.permDeleteTitle',
          ['${_previews.length}'],
        )),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                tr(context, 'tasks.archive.permDeleteDescription'),
                style: ZType.body.copyWith(color: ZInk.soft(context)),
              ),
              const SizedBox(height: 18),
              _archiveClearDeleteSection(context),
              const SizedBox(height: 18),
              _archiveClearKeepSection(context),
              const SizedBox(height: 18),
              _archiveClearCannotSection(context),
              const SizedBox(height: 4),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _phase == _ArchiveClearPhase.running
                ? null
                : () => Navigator.of(context).pop(false),
            child: Text(tr(context, 'common.cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: (_phase == _ArchiveClearPhase.running ||
                    _previews.isEmpty)
                ? null
                : _runExecute,
            child: Text(
              _phase == _ArchiveClearPhase.running
                  ? tr(context, 'tasks.archive.working')
                  : trP(
                      context,
                      'tasks.archive.deleteCount',
                      ['${_previews.length}'],
                    ),
            ),
          ),
        ],
      ),
    );
  }

  /// One confirmation-section header (design §4.2 visual spec): an 18px icon
  /// in [ZInk.iconNeutral], 8px gap, then the [ZType.heading] label.
  Widget _archiveClearSectionTitle(
    BuildContext context,
    IconData icon,
    String label,
  ) {
    return Row(
      children: [
        Icon(icon, size: 18, color: ZInk.iconNeutral(context)),
        const SizedBox(width: 8),
        Expanded(child: Text(label, style: ZType.heading)),
      ],
    );
  }

  /// The official「无」for an empty section: [ZType.sub], [ZInk.muted],
  /// 4px padding (design §4.2 visual spec).
  Widget _archiveClearNone(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(4),
      child: Text(
        tr(context, 'tasks.archive.none'),
        style: ZType.sub.copyWith(color: ZInk.muted(context)),
      ),
    );
  }

  /// One confirmation-list line (design §4.2 visual spec): 8/4 vertical and
  /// horizontal padding in [ZType.body]; an optional 16px leading icon with
  /// an 8px gap, tinted like the text. [left] widens the inset so the two
  /// fixed notes line up with the icon rows' text.
  Widget _archiveClearLine(
    BuildContext context,
    String text, {
    IconData? icon,
    Color? color,
    double left = 4,
  }) {
    final effective = color ?? ZInk.solid(context);
    final style = ZType.body.copyWith(color: effective);
    return Padding(
      padding: EdgeInsets.fromLTRB(left, 8, 4, 8),
      child: icon == null
          ? Text(text, style: style)
          : Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(icon, size: 16, color: effective),
                const SizedBox(width: 8),
                Expanded(child: Text(text, style: style)),
              ],
            ),
    );
  }

  /// 「将删除」: one `deleteItem` line per deletable preview.
  Widget _archiveClearDeleteSection(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _archiveClearSectionTitle(
          context,
          ZSymbols.delete,
          tr(context, 'tasks.archive.willDelete'),
        ),
        const SizedBox(height: 8),
        if (_previews.isEmpty)
          _archiveClearNone(context)
        else
          for (final MapEntry(key: id, value: preview) in _previews.entries)
            _archiveClearLine(
              context,
              trP(
                context,
                'tasks.archive.deleteItem',
                [
                  _titleOf(id),
                  '${_childSessionCount(preview.sessionIds)}',
                  '${preview.deletedFiles}',
                ],
              ),
            ),
      ],
    );
  }

  /// 「将保留」: every independent fork, every retained attachment, then the
  /// two fixed notes (design §4.2).
  Widget _archiveClearKeepSection(BuildContext context) {
    final forks = <ArchivalSessionRef>[
      for (final p in _previews.values) ...p.forks,
    ];
    final artifacts = <ArchivalRetainedArtifact>[
      for (final p in _previews.values) ...p.retainedArtifacts,
    ];
    final rows = <Widget>[
      for (final fork in forks)
        _archiveClearLine(
          context,
          trP(
            context,
            'tasks.archive.keepFork',
            [fork.title.trim().isEmpty ? fork.sessionId : fork.title],
          ),
          icon: ZSymbols.fork_right,
        ),
      for (final artifact in artifacts)
        _archiveClearLine(
          context,
          trP(
            context,
            'tasks.archive.keepAttachment',
            [
              artifact.fileName,
              artifact.referrers.isEmpty
                  ? tr(context, 'tasks.archive.previousReference')
                  : artifact.referrers
                      .map((r) =>
                          r.title.trim().isEmpty ? r.sessionId : r.title)
                      .join(', '),
            ],
          ),
          icon: ZSymbols.attach_file,
        ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _archiveClearSectionTitle(
          context,
          ZSymbols.fork_right,
          tr(context, 'tasks.archive.willKeep'),
        ),
        const SizedBox(height: 8),
        if (rows.isEmpty)
          _archiveClearNone(context)
        else
          ...rows,
        _archiveClearLine(
          context,
          tr(context, 'tasks.archive.keepShares'),
          color: ZInk.soft(context),
          left: 28,
        ),
        _archiveClearLine(
          context,
          tr(context, 'tasks.archive.keepExternal'),
          color: ZInk.soft(context),
          left: 28,
        ),
      ],
    );
  }

  /// Why [id] sits in「本次无法删除」: its blocked reason, or the batch error
  /// code when the precheck itself failed.
  String? _cannotReasonOf(String id) {
    final result = _results[id];
    return result?.preview?.blockedReason ?? result?.errorCode;
  }

  /// 「本次无法删除」: blocked previews and precheck failures, each with its
  /// reason through [_archiveFailureCopy] (design §4.2).
  Widget _archiveClearCannotSection(BuildContext context) {
    final blocked = <String>[
      for (final id in widget.taskIds)
        if (!_previews.containsKey(id)) id,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _archiveClearSectionTitle(
          context,
          ZSymbols.warning_amber,
          tr(context, 'tasks.archive.cannotDelete'),
        ),
        const SizedBox(height: 8),
        if (blocked.isEmpty)
          _archiveClearNone(context)
        else
          for (final id in blocked)
            _archiveClearLine(
              context,
              '${_titleOf(id)} — '
              '${_archiveFailureCopy(context, 'blocked', _cannotReasonOf(id))}',
            ),
      ],
    );
  }

  /// One result-phase detail line (design §4.3): a 16px status icon, the task
  /// text, and the retained-attachment count / blocked reason / incomplete
  /// retry copy (design §4.4 visual spec).
  Widget _archiveClearResultRow(
    BuildContext context,
    String title,
    _ArchiveClearRowStatus status,
    String? extra,
  ) {
    final (IconData icon, Color iconColor, Color textColor) = switch (status) {
      _ArchiveClearRowStatus.deleted => (
          ZSymbols.check,
          ZInk.successTone(context),
          ZInk.solid(context),
        ),
      _ArchiveClearRowStatus.failed => (
          ZSymbols.warning_amber,
          ZInk.warningTone(context),
          ZInk.solid(context),
        ),
      _ArchiveClearRowStatus.skipped => (
          ZSymbols.block,
          ZInk.muted(context),
          ZInk.soft(context),
        ),
    };
    final String text;
    switch (status) {
      case _ArchiveClearRowStatus.deleted:
        text = trP(
          context,
          'tasks.archive.deletedResult',
          [title, extra ?? '0'],
        );
      case _ArchiveClearRowStatus.skipped:
        text = '$title — ${_archiveFailureCopy(context, 'blocked', extra)}';
      case _ArchiveClearRowStatus.failed:
        text = '$title — ${_archiveFailureCopy(context, 'incomplete', null)}';
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: iconColor),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: ZType.body.copyWith(color: textColor),
            ),
          ),
        ],
      ),
    );
  }
}

/// `permissionTag`/`userInputTag`: 「等待确认」 amber mini-pill.
Widget _awaitingTag(BuildContext context) {
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
    decoration: BoxDecoration(
      color: ZColors.warning.withValues(alpha: 0.16),
      borderRadius: BorderRadius.circular(ZRadius.mini),
    ),
    child: Text(
      tr(context, 'tasks.awaiting'),
      style: ZType.caption.copyWith(
        fontWeight: FontWeight.w500,
        color: ZInk.warningTone(context),
      ),
    ),
  );
}

/// Row-level 「对话」 chip for conversation (draft-*) sessions that the
/// directory merges into the default card. Same neutral shape as the card
/// header's `_kindBadge`: the row type is constant information, not a
/// warning state.
Widget _conversationTag(BuildContext context) {
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
    decoration: BoxDecoration(
      color: ZInk.tile(context),
      borderRadius: BorderRadius.circular(ZRadius.mini),
    ),
    child: Text(
      tr(context, 'tasks.workspaceKind.conversation'),
      style: ZType.caption.copyWith(color: ZInk.faint(context)),
    ),
  );
}

/// Stable data identity of one task row (2026-11-19 scroll-perf): a record
/// so `didUpdateWidget` compares field-by-field without touching the entry
/// object (the directory hands out fresh maps on every frame).
typedef _TaskRowData = ({
  String title,
  String subtitle,
  String phase,
  String phaseLabel,
  String? branch,
  bool awaiting,
  bool unread,
  bool conversation,
  bool highlight,
  Color? groupDot,
});

/// One task row, identity-keyed by the session id and content-cached across
/// parent rebuilds. The data record equals when nothing the row renders
/// changed — the cached subtree is then reused as-is. The swipe tray lives
/// INSIDE this keyed subtree, so a row that trades places (activity
/// reordering) keeps its open/closed gesture state attached to its own task
/// instead of the slot it used to occupy (PRD acceptance 2).
class _TaskRowView extends StatefulWidget {
  const _TaskRowView({
    super.key,
    required this.data,
    required this.actions,
    required this.onTap,
    required this.onLongPress,
  });

  final _TaskRowData data;
  final List<SwipeAction> actions;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  State<_TaskRowView> createState() => _TaskRowViewState();
}

class _TaskRowViewState extends State<_TaskRowView> {
  Widget? _content;

  @override
  void didUpdateWidget(covariant _TaskRowView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Callbacks are dereferenced off `widget` at event time and the swipe
    // actions live outside the cached content, so data is the whole compare
    // surface.
    if (oldWidget.data != widget.data) _content = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Theme / locale / text-scale flips invalidate captured styles and
    // `tr()` strings baked into the cached subtree.
    _content = null;
  }

  @override
  Widget build(BuildContext context) {
    final content = _content ??= _buildContent(context);
    return Padding(
      padding:
          const EdgeInsets.symmetric(horizontal: 8, vertical: ZListRow.gap),
      child: SwipeActionsRow(
        actions: widget.actions,
        trayRadius: ZRadius.field,
        childRadius: ZRadius.field,
        // Row-level repaint isolation: ListView's automatic boundary covers
        // the whole card, so a running row's constantly animating PhasePill
        // spinner would otherwise repaint every sibling row in that card.
        child: RepaintBoundary(child: content),
      ),
    );
  }

  Widget _buildContent(BuildContext context) {
    final data = widget.data;
    return Material(
      color: data.highlight
          ? Colors.white.withValues(alpha: 0.1)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(ZRadius.field),
      child: ZPressRow(
        borderRadius: BorderRadius.circular(ZRadius.field),
        onTap: () => widget.onTap(),
        onLongPress: () => widget.onLongPress(),
        // Row height follows the content: ZListRow.padding only (R5).
        child: Padding(
          padding: ZListRow.padding,
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        if (data.groupDot != null) ...[
                          Container(
                            width: ZListRow.dot,
                            height: ZListRow.dot,
                            decoration: BoxDecoration(
                              color: data.groupDot,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        if (data.unread) ...[
                          Container(
                            width: ZListRow.dot,
                            height: ZListRow.dot,
                            decoration: BoxDecoration(
                              color: ZInk.accent(context),
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        Expanded(
                          child: Text(
                            data.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: ZType.bodyStrong,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        if (data.awaiting) ...[
                          _awaitingTag(context),
                          const SizedBox(width: 6),
                        ],
                        // Type (constant) after state (transient), and a
                        // neutral chip so it never competes with the
                        // awaiting warning tone.
                        if (data.conversation) ...[
                          _conversationTag(context),
                          const SizedBox(width: 6),
                        ],
                        // Read-only worktree branch (R2): display only,
                        // no tap target.
                        if (data.branch != null) ...[
                          TaskBranchChip(branchName: data.branch!),
                          const SizedBox(width: 6),
                        ],
                        Expanded(
                          child: Text(
                            data.subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: ZType.sub.copyWith(
                              color: ZInk.faint(context),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              PhasePill(
                  label: data.phaseLabel, phase: data.phase, solid: true),
            ],
          ),
        ),
      ),
    );
  }
}
