import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:zgo/notifications/notification_service.dart';
import 'package:zgo/notifications/notify_rules.dart';
import 'package:zgo/notifications/phase_snapshot_store.dart';
import 'package:zgo/protocol/automation.dart';
import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/protocol/off_peak.dart';
import 'package:zgo/state/device_session.dart';
import 'package:zgo/state/notification_hub.dart';
import 'package:zgo/state/task_directory.dart';
import 'package:zgo/ui/ui_settings.dart';

/// Records what the hub would have shown; plugin-backed members no-op.
class RecordingService implements NotificationService {
  @override
  bool isReady = true;
  final shown =
      <(NotifyChannel, int, String, String, Map<String, dynamic>)>[];

  @override
  Future<void> show(NotifyChannel channel, int id, String title,
      String body, Map<String, dynamic> payload,
      {List<AndroidNotificationAction>? actions}) async {
    shown.add((channel, id, title, body, payload));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Fake device link with a real SessionsIndexState (snapshots applied in
/// place) plus table-backed automation / off-peak ports.
class FakeNotifiableSession extends ChangeNotifier
    implements NotifiableSession {
  @override
  final String deviceId;
  @override
  DeviceStatus status;
  @override
  Map<String, dynamic> offPeakScope = const {};

  @override
  Map<String, dynamic> get automationScope => const {'workspacePath': '/repo'};

  @override
  Future<WorkspacePrep> prepareWorkspace() async =>
      WorkspacePrep.fromMap(const {});

  List<Map<String, dynamic>> automationItems = [];
  List<Map<String, dynamic>> offPeakTasks = [];

  /// Relay task overview of every workspace (empty until one arrives).
  @override
  List<Map<String, dynamic>> relayTasks = [];

  /// Cold-start sync settled signal. Existing routes model a session whose
  /// sync already settled (the hub opens the startup gate at tracking);
  /// cold-start tests flip this to false and later to true.
  @override
  bool startupSyncSettled = true;

  @override
  TaskDirectory get taskDirectory => directoryOverride ??
      TaskDirectory(relayTasks: relayTasks, sessions: sessions);

  /// Test injection point for the payload fallback's window: the merged
  /// directory lags the raw overview (the default getter is same-frame
  /// with [relayTasks], so the gap is otherwise untestable here).
  TaskDirectory? directoryOverride;

  /// Background-poll bindings: the hub must ride the passive ones, so the
  /// counters separate the two paths in assertions.
  int automationPlainCalls = 0;
  int automationPassiveCalls = 0;
  int offPeakPlainCalls = 0;
  int offPeakPassiveCalls = 0;

  @override
  late final AutomationPort automation = AutomationPort(
    (m, a) async {
      automationPlainCalls += 1;
      return automationItems;
    },
    newWire: false,
    passiveCall: (m, a) async {
      automationPassiveCalls += 1;
      return automationItems;
    },
  );
  @override
  late final OffPeakPort offPeak = OffPeakPort(
    (m, a) async {
      offPeakPlainCalls += 1;
      return offPeakTasks;
    },
    newWire: false,
    passiveCall: (m, a) async {
      offPeakPassiveCalls += 1;
      return offPeakTasks;
    },
  );

  final SessionsIndexState _state = SessionsIndexState();

  /// Like the real session: [sessions] stays null until the workspace
  /// subscription is up. That window is when the hub adopts the disk
  /// baseline, so tests of the restart path must start with it closed.
  bool sessionsReady = true;

  FakeNotifiableSession(this.deviceId,
      {this.status = DeviceStatus.connected, this.sessionsReady = true});

  @override
  SessionsIndexState? get sessions => sessionsReady ? _state : null;

  /// Applies a full snapshot (title/phase per session) and notifies.
  ///
  /// This is the LIVE / SIDECAR source: the sessions-index schema carries no
  /// `workspacePath` (probe3162_p1), so every row made here merges as
  /// `relayAnchored == false` — the shape whose terminal rows must never
  /// become catch-up notices (the 2026-11-08 acceptance burst). Give a relay
  /// row the path instead via [setRelayTasks] when a test needs an anchored
  /// row.
  void setEntries(List<(String, String, String)> entries) {
    setEntriesWithParent([
      for (final (id, title, phase) in entries) (id, title, phase, parent: null),
    ]);
  }

  /// Same, with an optional parentSessionId per row (subagent sessions).
  void setEntriesWithParent(
      List<(String, String, String, {String? parent})> entries) {
    _state.applyFrame({
      'toSeq': (_state.seq + 1),
      'payload': {
        'kind': 'snapshot',
        'snapshot': {
          'sessions': [
            for (final (id, title, phase, parent: parent) in entries)
              {
                'sessionId': id,
                'title': title,
                'phase': phase,
                // The sessions-index schema carries the row's last activity;
                // the catch-up age bound reads it (see taskCatchUpWindow).
                'lastActivityAt': DateTime.now().millisecondsSinceEpoch,
                if (parent != null) 'parentSessionId': parent,
              },
          ],
        },
      },
    }, onGap: () {});
    notifyListeners();
  }

  /// Applies a relay task overview and notifies, like
  /// `DeviceSession._onWorkspaceListUpdated`.
  ///
  /// This is the RELAY source. The anchor the catch-up edges require is
  /// OVERVIEW MEMBERSHIP (the hub checks this session's relayTasks by id),
  /// not the merged row's raw origin fields — a live overlay of the same id
  /// drops `workspacePath`/`workspaceIdentity` in the merge, and the anchor
  /// must survive that overlay (the active workspace always has one).
  void setRelayTasks(List<Map<String, dynamic>> tasks) {
    relayTasks = tasks;
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('taskCompletionEvents (pure rules)', () {
    test('fires once per running→terminal transition', () {
      final events = taskCompletionEvents(
        previousPhases: {'s1': 'running', 's2': 'running', 's3': 'draft'},
        sessions: [
          (
            sessionId: 's1',
            title: '修复登录',
            phase: 'completedSuccess',
            parentSessionId: null,
            relayAnchored: true,
          ),
          (
            sessionId: 's2',
            title: '部署',
            phase: 'error',
            parentSessionId: null,
            relayAnchored: true,
          ),
          (
            sessionId: 's3',
            title: '草稿任务',
            phase: 'completedSuccess',
            parentSessionId: null,
            relayAnchored: true,
          ),
        ],
      );
      expect(events, hasLength(2));
      expect(events[0].failed, isFalse);
      expect(events[1].failed, isTrue);
    });

    test('re-running fires again; unchanged terminal stays silent', () {
      const sessions = [
        (sessionId: 's1', title: 't', phase: 'completedSuccess',
         parentSessionId: null, relayAnchored: true)
      ];
      expect(
          taskCompletionEvents(
              previousPhases: {'s1': 'running'}, sessions: sessions),
          hasLength(1));
      expect(
          taskCompletionEvents(
              previousPhases: {'s1': 'completedSuccess'},
              sessions: sessions),
          isEmpty);
    });

    test('error → completedSuccess corrects the earlier failed notice', () {
      const sessions = [
        (sessionId: 's1', title: 't', phase: 'completedSuccess',
            parentSessionId: null, relayAnchored: true)
      ];
      // The real completion follows a (possibly spurious) error without a
      // running gap — the correction edge must still notify it.
      final events = taskCompletionEvents(
          previousPhases: {'s1': 'error'}, sessions: sessions);
      expect(events, hasLength(1));
      expect(events.single.failed, isFalse);
      // Other terminal→terminal combinations stay silent.
      expect(
          taskCompletionEvents(
              previousPhases: {'s1': 'error'},
              sessions: [
                (sessionId: 's1', title: 't', phase: 'error',
                    parentSessionId: null, relayAnchored: true)
              ]),
          isEmpty);
      expect(
          taskCompletionEvents(
              previousPhases: {'s1': 'completedInterrupted'},
              sessions: sessions),
          isEmpty);
    });

    test('prewarming counts as running; empty title falls back to id', () {
      final events = taskCompletionEvents(
        previousPhases: {'s1': 'prewarming'},
        sessions: [
          (sessionId: 's1', title: '', phase: 'error', parentSessionId: null,
              relayAnchored: true)
        ],
      );
      expect(events.single.title, 's1');
      expect(events.single.failed, isTrue);
    });

    test('subagent rows (parentSessionId set) never notify', () {
      final events = taskCompletionEvents(
        previousPhases: {'s1': 'running', 's2': 'running'},
        sessions: [
          (
            sessionId: 's1',
            title: '主任务',
            phase: 'running',
            parentSessionId: null,
            relayAnchored: true,
          ),
          (
            sessionId: 's2',
            title: '子代理',
            phase: 'completedSuccess',
            parentSessionId: 's1',
            relayAnchored: true,
          ),
        ],
      );
      expect(events, isEmpty);
    });

    test('unseen terminal rows notify only when the catch-up edge is on', () {
      const sessions = [
        (sessionId: 'gone', title: '', phase: 'completedSuccess',
            parentSessionId: null, relayAnchored: true),
      ];
      // Default (cold-start first diff): an unseen terminal row is history.
      expect(
          taskCompletionEvents(previousPhases: {}, sessions: sessions),
          isEmpty);

      final events = taskCompletionEvents(
          previousPhases: {}, sessions: sessions, catchUpEdges: true);
      expect(events, hasLength(1));
      expect(events.single.sessionId, 'gone');
      expect(events.single.title, 'gone', reason: 'empty title falls back');
    });

    test('the newcomer edge respects the baseline and the phase vocabulary',
        () {
      List<TaskCompletionEvent> diff(
              Map<String, String> prev,
              List<
                      ({
                        String sessionId,
                        String title,
                        String phase,
                        String? parentSessionId,
                        bool relayAnchored,
                      })>
                  rows) =>
          taskCompletionEvents(
              previousPhases: prev, sessions: rows, catchUpEdges: true);

      // A plain terminal newcomer: one event.
      expect(
          diff({}, [
            (sessionId: 'n1', title: 't', phase: 'error',
                parentSessionId: null, relayAnchored: true)
          ]),
          hasLength(1));
      // A baselined row is never a newcomer, whatever its phase.
      expect(
          diff({'n1': 'running'}, [
            (sessionId: 'n1', title: 't', phase: 'running',
                parentSessionId: null, relayAnchored: true)
          ]),
          isEmpty);
      // Still-running and idle newcomers are not completion events.
      expect(
          diff({}, [
            (sessionId: 'n1', title: 't', phase: 'running',
                parentSessionId: null, relayAnchored: true),
            (sessionId: 'n2', title: 't', phase: 'idle',
                parentSessionId: null, relayAnchored: true),
          ]),
          isEmpty);
      // A terminal subagent newcomer is still a child, not a task.
      expect(
          diff({}, [
            (sessionId: 'n1', title: 't', phase: 'completedSuccess',
                parentSessionId: 'p1', relayAnchored: true)
          ]),
          isEmpty);
    });

    test('an unanchored (sidecar/live) terminal newcomer stays silent', () {
      // The 2026-11-08 acceptance burst: reconnect re-arrives the sidecar
      // snapshots of every workspace, and their terminal sessions are old
      // conversations — never fresh completions. Only the relay overview
      // anchors a row, so an unanchored terminal row must not notify however
      // long the baseline has been alive.
      const sessions = [
        (sessionId: 'side1', title: '旧会话一', phase: 'completedSuccess',
            parentSessionId: null, relayAnchored: false),
        (sessionId: 'side2', title: '旧会话二', phase: 'error',
            parentSessionId: null, relayAnchored: false),
      ];
      expect(
          taskCompletionEvents(
              previousPhases: {}, sessions: sessions, catchUpEdges: true),
          isEmpty,
          reason: 'unanchored terminal rows are history, not newcomers');

      // The same rows ARE anchored once the relay overview covers them — the
      // gate is the anchor, not the source per se.
      expect(
          taskCompletionEvents(
              previousPhases: {},
              sessions: [
                for (final s in sessions)
                  (
                    sessionId: s.sessionId,
                    title: s.title,
                    phase: s.phase,
                    parentSessionId: s.parentSessionId,
                    relayAnchored: true,
                  ),
              ],
              catchUpEdges: true),
          hasLength(2));
    });

    test('idle start fires only past the priming diff and only when '
        'anchored', () {
      const anchored = [
        (sessionId: 'tgt', title: '靶子任务', phase: 'completedSuccess',
            parentSessionId: null, relayAnchored: true),
      ];
      const unanchored = [
        (sessionId: 'tgt', title: '靶子任务', phase: 'completedSuccess',
            parentSessionId: null, relayAnchored: false),
      ];

      // The acceptance shape: the app last learned `idle` (the target was
      // sent, then HOME within 3s), and the turn ran to completion while the
      // app was backgrounded. Without the idle-start edge the baseline holds
      // idle forever and the completion never notifies.
      final events = taskCompletionEvents(
          previousPhases: {'tgt': 'idle'},
          sessions: anchored,
          catchUpEdges: true);
      expect(events, hasLength(1));
      expect(events.single.sessionId, 'tgt');
      expect(events.single.phase, 'completedSuccess');

      // First diff of a device (cold start): an idle→terminal step is
      // history, exactly like a first-sight terminal row.
      expect(
          taskCompletionEvents(
              previousPhases: {'tgt': 'idle'}, sessions: anchored),
          isEmpty);
      // Unanchored rows never take the edge (sidecar replay guard).
      expect(
          taskCompletionEvents(
              previousPhases: {'tgt': 'idle'},
              sessions: unanchored,
              catchUpEdges: true),
          isEmpty);
      // Only a TERMINAL next sight is a completion: a step to running is the
      // ordinary running→terminal path's business.
      expect(
          taskCompletionEvents(
              previousPhases: {'tgt': 'idle'},
              sessions: [
                (sessionId: 'tgt', title: '靶子任务', phase: 'running',
                    parentSessionId: null, relayAnchored: true)
              ],
              catchUpEdges: true),
          isEmpty);
    });

    test('catch-up edges respect the completion window', () {
      final now = DateTime.now().millisecondsSinceEpoch;
      ({
        String sessionId,
        String title,
        String phase,
        String? parentSessionId,
        bool relayAnchored
      }) row(String id, String phase) => (
            sessionId: id,
            title: id,
            phase: phase,
            parentSessionId: null,
            relayAnchored: true,
          );

      bool fires(
        int at, {
        Map<String, String> prev = const {},
        String phase = 'completedSuccess',
      }) =>
          taskCompletionEvents(
            previousPhases: prev,
            sessions: [row('t', phase)],
            catchUpEdges: true,
            lastActivityAt: {'t': at},
            nowMs: now,
          ).isNotEmpty;

      final fresh = now - const Duration(minutes: 5).inMilliseconds;
      final stale = now - const Duration(hours: 2).inMilliseconds;

      // A terminal newcomer inside the window notifies; one outside it is
      // history (the 2026-11-26 02:34 residue).
      expect(fires(fresh), isTrue);
      expect(fires(stale), isFalse);
      // Idle start: the running leg played out off-screen, so the completion
      // must still be recent.
      expect(fires(fresh, prev: {'t': 'idle'}), isTrue);
      expect(fires(stale, prev: {'t': 'idle'}), isFalse);
      // A row with no timestamp cannot prove freshness.
      expect(
          taskCompletionEvents(
            previousPhases: {},
            sessions: [row('t', 'completedSuccess')],
            catchUpEdges: true,
            nowMs: now,
          ),
          isEmpty);
    });
  });

  group('relay overview rows (session-entry mapping)', () {
    // The hub's base table is built from this mapping: every workspace's
    // tasks arrive as `displayStatus`, the diff vocabulary is `phase`.
    SessionEntry row(Map<String, dynamic> task) =>
        SessionEntry.fromRelayTask(task);

    test('maps the four displayStatus values onto phases', () {
      String phaseOf(String status) =>
          row({'taskId': 't1', 'title': '任务', 'displayStatus': status}).phase;
      expect(phaseOf('idle'), 'idle');
      expect(phaseOf('running'), 'running');
      expect(phaseOf('completed'), 'completedSuccess');
      expect(phaseOf('error'), 'error');
    });

    test('an absent displayStatus reads as idle; taskId is the session id',
        () {
      final entry = row({'taskId': 't9', 'title': '无状态'});
      expect(entry.sessionId, 't9');
      expect(entry.phase, 'idle');
      // The overview carries no parent link, so its rows are top-level tasks
      // (child sessions only ever ride the subscribed index).
      expect(entry.parentSessionId, isNull);
    });
  });

  group('offPeakEvents (pure rules)', () {
    test('notifies on transitions only', () {
      var events = offPeakEvents(
        previousStatuses: {'t1': 'queued', 't2': 'running'},
        tasks: [
          OffPeakTask({'offPeakTaskId': 't1', 'status': 'completed'}),
          OffPeakTask({'offPeakTaskId': 't2', 'status': 'failed'}),
        ],
      );
      expect(events, hasLength(2));
      expect(events[0].failed, isFalse);
      expect(events[1].failed, isTrue);

      events = offPeakEvents(
        previousStatuses: {'t1': 'completed', 't2': 'failed'},
        tasks: [
          OffPeakTask({'offPeakTaskId': 't1', 'status': 'completed'}),
          OffPeakTask({'offPeakTaskId': 't2', 'status': 'failed'}),
        ],
      );
      expect(events, isEmpty);
    });

    test('first sight of already-finished history stays silent', () {
      final events = offPeakEvents(
        previousStatuses: {},
        tasks: [
          OffPeakTask({
            'offPeakTaskId': 't1',
            'status': 'completed',
            'finishedAt': 123,
          }),
        ],
      );
      expect(events, isEmpty);
    });
  });

  group('automationRunEvents (pure rules)', () {
    test('notifies when lastRunAt bumps, classifying failures', () {
      final now = DateTime.now().millisecondsSinceEpoch;
      final events = automationRunEvents(
        previousLastRunAt: {'a1': now - 100, 'a2': now - 100},
        items: [
          AutomationItem({
            'automationId': 'a1',
            'title': '日报',
            'lastRunAt': now,
            'lastResult': 'success'
          }),
          AutomationItem({
            'automationId': 'a2',
            'title': '备份',
            'lastRunAt': now,
            'lastResult': 'error'
          }),
        ],
      );
      expect(events, hasLength(2));
      expect(events[0].failed, isFalse);
      expect(events[1].failed, isTrue);
    });

    test('first sight of an old run stays silent', () {
      final old = DateTime.now()
          .subtract(const Duration(hours: 2))
          .millisecondsSinceEpoch;
      expect(
          automationRunEvents(
            previousLastRunAt: {},
            items: [AutomationItem({'automationId': 'a1', 'lastRunAt': old})],
          ),
          isEmpty);
    });
  });

  group('NotificationService.ensureCopy (empty-copy fallback)', () {
    test('blank title/body fall back to the channel name', () {
      final (title, body) = NotificationService.ensureCopy(
          'zh-CN', NotifyChannel.offPeak, '', '');
      expect(title, '闲时事件');
      expect(body, '闲时事件');
    });

    test('whitespace-only counts as blank; title backfills the body', () {
      final (title, body) =
          NotificationService.ensureCopy('zh-CN', NotifyChannel.tasks, '  ', ' ');
      expect(title, '任务事件');
      expect(body, '任务事件');
    });

    test('real copy passes through untouched, en table honoured', () {
      final (title, body) = NotificationService.ensureCopy(
          'en', NotifyChannel.automations, 'Backup', '');
      expect(title, 'Backup');
      expect(body, 'Backup');
    });
  });

  group('NotificationHub glue', () {
    late RecordingService service;
    late UiSettings ui;
    late NotificationHub hub;
    late FakeNotifiableSession session;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      service = RecordingService();
      ui = UiSettings();
      await ui.load();
      hub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          // Zero window: the confirm timer fires on the next event-loop
          // turn, so tests mutate state then pumpEventQueue.
          taskConfirmWindow: Duration.zero,
          errorConfirmWindow: Duration.zero,
          // These tests drive single edges off a stable baseline; the
          // regression guard needs real elapsed time to expire, so it has
          // its own group below with a 200ms window.
          regressionHysteresis: Duration.zero);
      session = FakeNotifiableSession('d1');
      hub.syncWith([session]);
      // The first diff waits for the disk baseline read (design D3): let it
      // land, as the production frame cadence would.
      await pumpEventQueue();
    });

    test('task running→completed notifies with deep-link payload', () async {
      session.setEntries([('s1', '修复登录', 'running')]);
      expect(service.shown, isEmpty);
      session.setEntries([('s1', '修复登录', 'completedSuccess')]);
      await pumpEventQueue();

      expect(service.shown, hasLength(1));
      final (channel, _, title, body, payload) = service.shown.single;
      expect(channel, NotifyChannel.tasks);
      expect(title, '任务完成');
      expect(body, '修复登录');
      expect(payload, {
        'type': 'task',
        'deviceId': 'd1',
        'sessionId': 's1',
        'title': '修复登录',
      });
    });

    test('a task of a non-active workspace carries its ownership fields',
        () async {
      // The notification covers EVERY workspace; the tap side needs the
      // row's own origin fields to point the bridge before subscribing
      // (design 11-07 R1). The live index knows nothing of this row — the
      // relay overview is its only source.
      session.setRelayTasks([
        {
          'taskId': 'r1',
          'title': '中继任务',
          'workspacePath': '/repo/beta',
          'workspaceIdentity': 'beta',
          'displayStatus': 'running',
          'updatedAt': 1,
        },
      ]);
      session.setRelayTasks([
        {
          'taskId': 'r1',
          'title': '中继任务',
          'workspacePath': '/repo/beta',
          'workspaceIdentity': 'beta',
          'displayStatus': 'completed',
          'updatedAt': 2,
        },
      ]);
      await pumpEventQueue();

      expect(service.shown, hasLength(1));
      final payload = service.shown.single.$5;
      expect(payload['sessionId'], 'r1');
      expect(payload['workspacePath'], '/repo/beta');
      expect(payload['workspaceIdentity'], 'beta');
    });

    test('a row without origin fields keeps the payload keys absent',
        () async {
      // A live-only row of the active workspace carries no path: writing
      // an empty string would read as a real (unaddressable) scope.
      session.setEntries([('s1', '本地任务', 'running')]);
      session.setEntries([('s1', '本地任务', 'completedSuccess')]);
      await pumpEventQueue();

      final payload = service.shown.single.$5;
      expect(payload.containsKey('workspacePath'), isFalse);
      expect(payload.containsKey('workspaceIdentity'), isFalse);
    });

    test('a path-less merged row falls back to the raw relay row',
        () async {
      // The transient the 2026-11-07 acceptance hit (AC4): the raw
      // overview row carries the scope fields but the merged directory
      // still shows the path-less live copy — the payload must ride the
      // raw row's ownership or a cold-start tap dead-ends in
      // scopeUnknown.
      session.setEntries([('s1', '本地任务', 'running')]);
      // Directory lags: only the live index answers, the relay leg is
      // empty from the hub's merged view.
      session.directoryOverride = TaskDirectory(
        relayTasks: const [],
        sessions: session.sessions!,
      );
      session.relayTasks = [
        {
          'taskId': 's1',
          'title': '本地任务',
          'workspacePath': '/repo/alpha',
          'displayStatus': 'completed',
          'updatedAt': 2,
        },
      ];
      session.setEntries([('s1', '本地任务', 'completedSuccess')]);
      await pumpEventQueue();

      final payload = service.shown.single.$5;
      expect(payload['workspacePath'], '/repo/alpha');
    });

    test('master switch off silences but keeps tracking', () async {
      ui.notificationsEnabled = false;
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'error')]);
      expect(service.shown, isEmpty);

      // Re-enable: the next NEW transition notifies, no replay.
      ui.notificationsEnabled = true;
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$3, '任务完成');
    });

    test('a blip that reverts to running inside the window is dropped',
        () async {
      session.setEntries([('s1', 't', 'running')]);
      // Model-only helper turn flips the phase terminal for an instant…
      session.setEntries([('s1', 't', 'completedSuccess')]);
      // …then the real turn is still going and the phase reverts, all
      // before the confirm timer fires.
      session.setEntries([('s1', 't', 'running')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);
    });

    test('a terminal phase that persists notifies after the window',
        () async {
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'error')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$3, '任务失败');
    });

    test('subagent rows never notify end-to-end', () async {
      session.setEntriesWithParent([
        ('s1', '主任务', 'running', parent: null),
        ('s2', '子代理', 'running', parent: 's1'),
      ]);
      session.setEntriesWithParent([
        ('s1', '主任务', 'running', parent: null),
        ('s2', '子代理', 'completedSuccess', parent: 's1'),
      ]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);
    });

    test('channel switch off silences only that channel', () async {
      ui.notifyTasksEnabled = false;
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'completedSuccess')]);
      expect(service.shown, isEmpty);
    });

    test('reconnect does not replay old off-peak completions', () async {
      session.offPeakTasks = [
        {'offPeakTaskId': 'op1', 'title': 'CI 报告', 'status': 'running'},
      ];
      await hub.pollOffPeakNow();
      session.offPeakTasks = [
        {'offPeakTaskId': 'op1', 'title': 'CI 报告', 'status': 'completed'},
      ];
      await hub.pollOffPeakNow();
      expect(service.shown, hasLength(1));

      // Session leaves the hub (WebView handover / relay flap) and comes
      // back: the same completed task must NOT notify again.
      hub.syncWith([]);
      hub.syncWith([session]);
      await hub.pollOffPeakNow();
      expect(service.shown, hasLength(1),
          reason: 'status cache survives reconnects');
    });

    test('cold-start first poll baselines existing completions silently',
        () async {
      session.offPeakTasks = [
        {'offPeakTaskId': 'op1', 'title': '旧任务', 'status': 'completed'},
      ];
      await hub.pollOffPeakNow();
      expect(service.shown, isEmpty);
    });

    test('off-peak poll notifies completion with session deep-link',
        () async {
      session.offPeakTasks = [
        {'offPeakTaskId': 'op1', 'title': 'CI 报告', 'status': 'queued'},
      ];
      await hub.pollOffPeakNow();
      expect(service.shown, isEmpty); // queued is not an event

      session.offPeakTasks = [
        {
          'offPeakTaskId': 'op1',
          'title': 'CI 报告',
          'status': 'completed',
          'sessionId': 's-77',
        },
      ];
      await hub.pollOffPeakNow();

      expect(service.shown, hasLength(1));
      final (channel, _, title, body, payload) = service.shown.single;
      expect(channel, NotifyChannel.offPeak);
      expect(title, '闲时任务完成');
      expect(body, 'CI 报告');
      expect(payload['sessionId'], 's-77');
      expect(payload['type'], 'offPeak');
    });

    test('automation poll notifies fresh runs', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      session.automationItems = [
        {'automationId': 'a1', 'title': '日报', 'lastRunAt': now},
      ];
      await hub.pollAutomationsNow();

      expect(service.shown, hasLength(1));
      final (channel, _, title, body, payload) = service.shown.single;
      expect(channel, NotifyChannel.automations);
      expect(title, '自动化触发成功');
      expect(body, '日报');
      expect(payload['type'], 'auto');

      // Second poll with no change: silent.
      await hub.pollAutomationsNow();
      expect(service.shown, hasLength(1));
    });

    test('background polls ride the passive bindings', () async {
      session.offPeakTasks = [
        {'offPeakTaskId': 'op1', 'title': 'CI 报告', 'status': 'completed'},
      ];
      session.automationItems = [
        {'automationId': 'a1', 'title': '日报'},
      ];

      await hub.pollOffPeakNow();
      await hub.pollAutomationsNow();

      expect(session.offPeakPassiveCalls, 1);
      expect(session.automationPassiveCalls, 1);
      expect(session.offPeakPlainCalls, 0,
          reason: 'a background poll must not ride the escalating binding');
      expect(session.automationPlainCalls, 0);
    });

    test('untracking a removed device drops its history', () async {
      hub.syncWith(const []);
      expect(hub, isNotNull);
      // After untracking, polls have nothing to iterate.
      await hub.pollOffPeakNow();
      expect(service.shown, isEmpty);
    });

    /// A relay overview row as workspace-list-updated delivers it.
    Map<String, dynamic> relayTask(String id, String title, String status) => {
          'taskId': id,
          'title': title,
          'workspacePath': '/repo/beta',
          'workspaceIdentity': 'beta',
          'displayStatus': status,
          'updatedAt': 1,
        };

    test('a task of a non-subscribed workspace still notifies', () async {
      // The overview is the ONLY source for workspaces the native link never
      // subscribed: the sessions-index stays empty throughout.
      session.setRelayTasks([relayTask('rb1', '中继任务乙', 'running')]);
      expect(service.shown, isEmpty, reason: 'running is not an event');
      session.setRelayTasks([relayTask('rb1', '中继任务乙', 'completed')]);
      await pumpEventQueue();

      expect(service.shown, hasLength(1));
      final (channel, _, title, body, payload) = service.shown.single;
      expect(channel, NotifyChannel.tasks);
      expect(title, '任务完成');
      expect(body, '中继任务乙');
      expect(payload['sessionId'], 'rb1');
    });

    test('archived relay rows still enter the notification scope', () async {
      // ADR-0011 / design 10-29 §0.9: the hub keeps reading the merged
      // rows' `notificationRows(includeArchived: true)` view — an archived
      // task that finishes mid-run must still report its completion, and no
      // second derived layer is invented below it.
      Map<String, dynamic> archived(String status) => {
            ...relayTask('ra1', '已归档任务', status),
            'archived': true,
          };
      session.setRelayTasks([archived('running')]);
      expect(service.shown, isEmpty, reason: 'running is not an event');
      session.setRelayTasks([archived('completed')]);
      await pumpEventQueue();

      expect(service.shown, hasLength(1));
      final (channel, _, title, body, payload) = service.shown.single;
      expect(channel, NotifyChannel.tasks);
      expect(title, '任务完成');
      expect(body, '已归档任务');
      expect(payload['sessionId'], 'ra1');
    });

    test('the live index overrides a stale overview row', () async {
      session.setRelayTasks([relayTask('s1', '修复登录', 'running')]);
      session.setEntries([('s1', '修复登录', 'running')]);
      // The overview already says completed while the subscribed index still
      // knows the turn is going: the index wins, so this is not an edge.
      session.setRelayTasks([relayTask('s1', '修复登录', 'completed')]);
      expect(service.shown, isEmpty, reason: 'index still says running');

      session.setEntries([('s1', '修复登录', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$3, '任务完成');
    });

    test('both sources reporting the same completion fire once', () async {
      session.setRelayTasks([relayTask('s1', '修复登录', 'running')]);
      session.setEntries([('s1', '修复登录', 'running')]);
      // The index reports the terminal phase first…
      session.setEntries([('s1', '修复登录', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));

      // …the overview catches up with the same phase: the shared baseline
      // has already flipped, so the second source is a no-op.
      session.setRelayTasks([relayTask('s1', '修复登录', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1), reason: 'no double notice');
    });

    test('the confirm window keeps a non-subscribed task alive', () async {
      // A real window, unlike the zero-window hub above: the post-window
      // re-check used to read only the sessions-index, where a task of
      // another workspace does not exist — it looked vanished and the
      // notice was dropped.
      final other = FakeNotifiableSession('d2');
      final slowHub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: const Duration(milliseconds: 20));
      slowHub.syncWith([other]);
      // Let the disk-baseline read open the first-diff gate (design D3), as
      // the production frame cadence does.
      await pumpEventQueue();
      other.setRelayTasks([relayTask('rb2', '别的任务', 'running')]);
      other.setRelayTasks([relayTask('rb2', '别的任务', 'completed')]);
      expect(service.shown, isEmpty, reason: 'still inside the window');

      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$4, '别的任务');
      slowHub.dispose();
    });

    test('the disk snapshot covers every workspace', () async {
      session.setRelayTasks([
        relayTask('rb1', '乙工作区运行中', 'running'),
        relayTask('rb2', '乙工作区已完成', 'completed'),
      ]);
      session.setEntries([('s1', '活跃区任务', 'running')]);
      await pumpEventQueue();

      final prefs = await SharedPreferences.getInstance();
      final saved =
          jsonDecode(prefs.getString('notify.taskPhases.d1')!) as Map;
      expect(saved['phases'], {
        'rb1': 'running',
        'rb2': 'completedSuccess',
        's1': 'running',
      });
    });
  });

  group('error soft-terminal confirm window', () {
    late RecordingService service;
    late UiSettings ui;
    late NotificationHub hub;
    late FakeNotifiableSession session;

    /// Test-scale windows: the completed edge keeps a SHORT window (the
    /// production 3s), the error edge a LONGER one (the production 10s) —
    /// the waits below only discriminate because short < wait < long.
    const shortWindow = Duration(milliseconds: 50);
    const longWindow = Duration(milliseconds: 250);

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      service = RecordingService();
      ui = UiSettings();
      await ui.load();
      hub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: shortWindow,
          errorConfirmWindow: longWindow,
          regressionHysteresis: Duration.zero);
      session = FakeNotifiableSession('d1');
      hub.syncWith([session]);
      // The first diff waits for the disk baseline read (design D3): let it
      // land, as the production frame cadence would.
      await pumpEventQueue();
    });

    tearDown(() => hub.dispose());

    test('the error window defaults to 10s, the completed one to 3s', () {
      final defaults = NotificationHub(
          service: service, ui: ui, deviceLabelOf: (id) => 'my-device');
      expect(defaults.errorConfirmWindow, const Duration(seconds: 10));
      expect(defaults.taskConfirmWindow, const Duration(seconds: 3));
      defaults.dispose();
    });

    test('error corrected to completedSuccess inside the long window '
        'never notifies the failure', () async {
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'error')]);
      // The short window elapses with the phase STILL error — the exact
      // production shape (the trailing helper's error persists), where the
      // old single window fired the false "任务失败".
      await Future<void>.delayed(shortWindow * 2);
      expect(service.shown, isEmpty, reason: 'error waits the long window');

      // The real completion lands inside the error window: the correction
      // edge replaces the pending error timer with a completed one.
      session.setEntries([('s1', 't', 'completedSuccess')]);
      await Future<void>.delayed(shortWindow * 3);
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$3, '任务完成');
    });

    test('a persistent error notifies after the long window, and a later '
        'correction still lands', () async {
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'error')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty, reason: 'inside the error window');

      // A real failure holds past the long window: notified, only delayed.
      await Future<void>.delayed(longWindow * 2);
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$3, '任务失败');

      // The >window flip keeps today's behavior: failure fired AND the
      // correction edge still notifies the real completion.
      session.setEntries([('s1', 't', 'completedSuccess')]);
      await Future<void>.delayed(shortWindow * 3);
      expect(service.shown, hasLength(2));
      expect(service.shown[1].$3, '任务完成');
    });

    test('completedSuccess keeps the short window, not the error one',
        () async {
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty, reason: 'inside the short window');

      // Shorter than the error window: had the completed edge borrowed it,
      // nothing would be shown yet.
      await Future<void>.delayed(shortWindow * 3);
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$3, '任务完成');
    });
  });

  group('phase regression guard (bridge flap)', () {
    late RecordingService service;
    late UiSettings ui;
    late NotificationHub hub;
    late FakeNotifiableSession session;

    /// Test-scale window. Checkpoints that assert a hold or a release pin
    /// the wall clock through [withClock]; only the expiry timers run on real
    /// time, and every timer-driven release is bounded-polled.
    const window = Duration(milliseconds: 200);

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      service = RecordingService();
      ui = UiSettings();
      await ui.load();
      hub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero,
          regressionHysteresis: window);
      session = FakeNotifiableSession('d1');
      hub.syncWith([session]);
      // The first diff waits for the disk baseline read (design D3): let it
      // land, as the production frame cadence would.
      await pumpEventQueue();
    });

    tearDown(() => hub.dispose());

    /// The phases the hub last wrote to disk for d1.
    Future<Map<String, dynamic>> savedPhases() async {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('notify.taskPhases.d1');
      return raw == null
          ? {}
          : (jsonDecode(raw) as Map)['phases'] as Map<String, dynamic>;
    }

    test('a stale running frame inside the window is not a regression',
        () async {
      session.setEntries([('s1', '修复登录', 'running')]);
      session.setEntries([('s1', '修复登录', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(await savedPhases(), {'s1': 'completedSuccess'});

      // The bridge recovered and its frame reports the finished task as
      // running again — shorter than the window, so the baseline holds.
      session.setEntries([('s1', '修复登录', 'running')]);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await pumpEventQueue();
      expect(await savedPhases(), {'s1': 'completedSuccess'},
          reason: 'the blip must not reach the disk baseline');

      // The fresh frame follows: the baseline never saw a running edge, so
      // there is no second running→terminal edge to notify.
      session.setEntries([('s1', '修复登录', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1), reason: 'no duplicate notice');
    });

    test('a running report held past the window reverts the baseline',
        () async {
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));

      // A real re-run: running long past the window, so the baseline (and
      // the disk copy) revert and the next completion is a fresh edge.
      session.setEntries([('s1', 't', 'running')]);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      session.setEntries([('s1', 't', 'running')]);
      await pumpEventQueue();
      expect(await savedPhases(), {'s1': 'running'});

      session.setEntries([('s1', 't', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(2), reason: 'the re-run notifies');
    });

    test('the window restarts when the running report goes away', () async {
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));

      // Blip, then back to terminal: the stopwatch is over.
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'completedSuccess')]);
      await pumpEventQueue();
      // Long past the first stopwatch, so a leaked timestamp would accept
      // the second blip at once.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      session.setEntries([('s1', 't', 'running')]);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await pumpEventQueue();
      expect(await savedPhases(), {'s1': 'completedSuccess'},
          reason: 'the second blip is timed from scratch');

      // Sustained this time: the fresh window expires and it reverts.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      session.setEntries([('s1', 't', 'running')]);
      await pumpEventQueue();
      expect(await savedPhases(), {'s1': 'running'});
      expect(service.shown, hasLength(1), reason: 'still not a completion');
    });

    test('a running report held past the window releases the baseline '
        'without any frame', () async {
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(await savedPhases(), {'s1': 'completedSuccess'});

      // A real re-run reports running and then NOTHING arrives: the window
      // must expire on its own and reach the disk baseline, not wait for the
      // next evaluation to notice.
      session.setEntries([('s1', 't', 'running')]);
      await Future<void>.delayed(window * 2 + window ~/ 2);
      await pumpEventQueue();
      expect(await savedPhases(), {'s1': 'running'},
          reason: 'the expiry alone must revert the disk baseline');

      // The completion that follows is a fresh edge: exactly one new notice.
      session.setEntries([('s1', 't', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(2), reason: 'one new notice, no replay');
    });

    test('a blip that returns to terminal inside the window leaves no trace',
        () async {
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));

      // Bridge flap: running for half the window, then terminal again.
      session.setEntries([('s1', 't', 'running')]);
      await Future<void>.delayed(window ~/ 2);
      session.setEntries([('s1', 't', 'completedSuccess')]);
      await pumpEventQueue();
      expect(await savedPhases(), {'s1': 'completedSuccess'},
          reason: 'the blip must not reach the disk baseline');

      // Past the would-be expiry: no timer may write running or notify.
      await Future<void>.delayed(window);
      await pumpEventQueue();
      expect(await savedPhases(), {'s1': 'completedSuccess'});
      expect(service.shown, hasLength(1), reason: 'no duplicate notice');
    });

    test('a task that left the merged view keeps its stopwatch', () async {
      // The checkpoints are scripted through [withClock]: a full-suite run
      // under load can stretch a real quarter-window past the whole window,
      // which used to turn the 0.75W hold into a flake. Only the expiry
      // timer runs on real time; its release is bounded-polled.
      final base = DateTime.now();
      var offset = Duration.zero;
      final clockHub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero,
          regressionHysteresis: window);
      final clockSession = FakeNotifiableSession('d1');
      addTearDown(clockHub.dispose);
      await withClock(Clock(() => base.add(offset)), () async {
        clockHub.syncWith([clockSession]);
        await pumpEventQueue();

        clockSession.setEntries([('s1', 't', 'running')]);
        clockSession.setEntries([('s1', 't', 'completedSuccess')]);
        await pumpEventQueue();
        expect(service.shown, hasLength(1));

        // Stale frame, then the task leaves the merged view entirely
        // (archived/deleted, or a snapshot without it). The baseline KEEPS a
        // tombstone now (union snapshot, 2026-11-08): a flap-back must not
        // read as an unseen newcomer — the cold-start burst fix.
        clockSession.setEntries([('s1', 't', 'running')]);
        offset = window ~/ 4;
        clockSession.setEntries(const []);
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'completedSuccess'},
            reason: 'the union baseline keeps the tombstone of a vanished row');

        // Back as running half a window after the stopwatch started: the
        // absence was a view flap, not a verdict, so the timing continues.
        offset = window ~/ 2;
        clockSession.setEntries([('s1', 't', 'running')]);
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'completedSuccess'},
            reason: 'inside the hysteresis window the tombstone holds');

        // Three quarters in, still held: the return did not restart the
        // clock (the repeat frame forces an evaluation at this instant).
        offset = window * 3 ~/ 4;
        clockSession.setEntries([('s1', 't', 'running')]);
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'completedSuccess'},
            reason: 'the absence and return do not reset the window');

        // Past the ORIGINAL expiry (well before a restarted window would
        // expire at 1.5W): the stopwatch continued across the absence. The
        // release is timer-driven, so poll from the scripted instant instead
        // of sleeping a real window.
        offset = window * 5 ~/ 4;
        for (var i = 0; i < 60; i++) {
          if ((await savedPhases())['s1'] == 'running') break;
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'running'});

        // …and the completion that follows is a fresh edge, not history.
        clockSession.setEntries([('s1', 't', 'completedSuccess')]);
        await pumpEventQueue();
        expect(service.shown, hasLength(2));
      });
    });

    test('a row still absent at expiry is not released and re-times on return',
        () async {
      // Scripted clock: the holds are decided at fixed instants. The one real
      // wait only gives the expiry timer time to fire while the row is absent;
      // the final release is bounded-polled.
      final base = DateTime.now();
      var offset = Duration.zero;
      final clockHub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero,
          regressionHysteresis: window);
      final clockSession = FakeNotifiableSession('d1');
      addTearDown(clockHub.dispose);
      await withClock(Clock(() => base.add(offset)), () async {
        clockHub.syncWith([clockSession]);
        await pumpEventQueue();

        clockSession.setEntries([('s1', 't', 'running')]);
        clockSession.setEntries([('s1', 't', 'completedSuccess')]);
        await pumpEventQueue();
        expect(service.shown, hasLength(1));

        // The re-run is reported, then the row leaves the merged view before
        // the window expires.
        clockSession.setEntries([('s1', 't', 'running')]);
        offset = window ~/ 4;
        clockSession.setEntries(const []);
        await pumpEventQueue();

        // Past the expiry with the row still absent: the timer must not write
        // running, and the tombstone holds. The bounded wait lets the real
        // timer actually fire at this scripted instant.
        offset = window * 5 ~/ 4;
        await Future<void>.delayed(window + window ~/ 4);
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'completedSuccess'},
            reason: 'an absent row must not release the baseline');

        // The row returns running: the stopwatch was dropped at expiry, so
        // the window re-times from this return.
        offset = window * 3 ~/ 2;
        clockSession.setEntries([('s1', 't', 'running')]);
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'completedSuccess'},
            reason: 'the returned row starts a fresh window');

        // Half a window after the return: still held (the repeat frame
        // forces an evaluation at this instant).
        offset = window * 7 ~/ 4;
        clockSession.setEntries([('s1', 't', 'running')]);
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'completedSuccess'});

        // A full window after the return: the pinned 2.5W checkpoint. The
        // release is timer-driven, so poll from the scripted instant instead
        // of sleeping exactly one window.
        offset = window * 5 ~/ 2;
        for (var i = 0; i < 60; i++) {
          if ((await savedPhases())['s1'] == 'running') break;
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'running'});

        clockSession.setEntries([('s1', 't', 'completedSuccess')]);
        await pumpEventQueue();
        expect(service.shown, hasLength(2));
      });
    });

    test('an untracked and re-tracked device re-times the stopwatch', () async {
      // Scripted clock: the original-expiry checkpoint is a frame at a fixed
      // instant, not three real quarter-windows; the release is polled.
      final base = DateTime.now();
      var offset = Duration.zero;
      final clockHub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero,
          regressionHysteresis: window);
      final clockSession = FakeNotifiableSession('d1');
      addTearDown(clockHub.dispose);
      await withClock(Clock(() => base.add(offset)), () async {
        clockHub.syncWith([clockSession]);
        await pumpEventQueue();

        clockSession.setEntries([('s1', 't', 'running')]);
        clockSession.setEntries([('s1', 't', 'completedSuccess')]);
        await pumpEventQueue();
        expect(service.shown, hasLength(1));

        // The rerun starts, then the device is untracked (handover/rebuild)
        // and re-tracked inside the window: untrack clears the stopwatch, so
        // the old instant must not survive into the fresh track.
        clockSession.setEntries([('s1', 't', 'running')]);
        offset = window ~/ 4;
        clockHub.syncWith(const []);
        clockHub.syncWith([clockSession]);
        await pumpEventQueue();

        // The fresh track adopted the disk baseline; the running report that
        // follows starts a NEW stopwatch.
        clockSession.setEntries([('s1', 't', 'running')]);
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'completedSuccess'});

        // Past the ORIGINAL expiry, inside the new window: still held. A
        // stopwatch that survived the untrack would release here; the repeat
        // frame forces that evaluation at the scripted instant.
        offset = window;
        clockSession.setEntries([('s1', 't', 'running')]);
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'completedSuccess'},
            reason: 'the re-track starts the window from scratch');

        // A full window after the fresh start: released.
        offset = window * 5 ~/ 4;
        for (var i = 0; i < 60; i++) {
          if ((await savedPhases())['s1'] == 'running') break;
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'running'});

        clockSession.setEntries([('s1', 't', 'completedSuccess')]);
        await pumpEventQueue();
        expect(service.shown, hasLength(2));
      });
    });

    test('a stale expiry timer cannot release a newer stopwatch', () async {
      // Scripted clock: the second start and the post-original-expiry hold
      // are fixed instants; the release is polled. The bounded wait lets any
      // still-armed real timer fire at the scripted checkpoint.
      final base = DateTime.now();
      var offset = Duration.zero;
      final clockHub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero,
          regressionHysteresis: window);
      final clockSession = FakeNotifiableSession('d1');
      addTearDown(clockHub.dispose);
      await withClock(Clock(() => base.add(offset)), () async {
        clockHub.syncWith([clockSession]);
        await pumpEventQueue();

        clockSession.setEntries([('s1', 't', 'running')]);
        clockSession.setEntries([('s1', 't', 'completedSuccess')]);
        await pumpEventQueue();
        expect(service.shown, hasLength(1));

        // First stopwatch starts, then the blip reverts inside the window.
        offset = window * 3 ~/ 4;
        clockSession.setEntries([('s1', 't', 'running')]);
        clockSession.setEntries([('s1', 't', 'completedSuccess')]);
        await pumpEventQueue();

        // A second stopwatch starts before the first would have expired: the
        // old timer must not release it early.
        clockSession.setEntries([('s1', 't', 'running')]);
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'completedSuccess'});

        // Past the first timer's expiry, before the second's: still held.
        offset = window * 11 ~/ 8;
        await Future<void>.delayed(window + window ~/ 4);
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'completedSuccess'},
            reason: 'the second stopwatch is timed from its own start');

        // A full window after the second start: released.
        offset = window * 7 ~/ 4;
        for (var i = 0; i < 60; i++) {
          if ((await savedPhases())['s1'] == 'running') break;
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'running'});
        expect(service.shown, hasLength(1));
      });
    });

    test('a lagging wall clock re-arms instead of stranding the stopwatch',
        () async {
      // The expiry timer runs on the monotonic clock; the guard compares
      // wall time. A backward slew makes the timer land "early" by the
      // guard's measure: without a re-arm the stopwatch would keep its
      // `since` with no timer, and only a later frame could release it.
      var fakeNow = DateTime.now();
      final clockHub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero,
          regressionHysteresis: window);
      final clockSession = FakeNotifiableSession('d1');
      addTearDown(clockHub.dispose);
      await withClock(Clock(() => fakeNow), () async {
        clockHub.syncWith([clockSession]);
        await pumpEventQueue();

        clockSession.setEntries([('s1', 't', 'running')]);
        clockSession.setEntries([('s1', 't', 'completedSuccess')]);
        await pumpEventQueue();
        expect(service.shown, hasLength(1));

        // The rerun starts, but the wall clock lags a hair behind the
        // monotonic timer.
        clockSession.setEntries([('s1', 't', 'running')]);
        fakeNow = fakeNow.add(window ~/ 20);
        // The first expiry fires at ~W real time while the wall clock is
        // still short: the guard holds, and the timer re-arms for the
        // remainder.
        await Future<void>.delayed(window + window ~/ 4);
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'completedSuccess'},
            reason: 'the early expiry must not release the baseline');

        // The wall clock now reaches the window: the re-armed timer
        // releases it without any frame. Poll instead of assuming one
        // exact tick — the re-arm delay is real time too.
        fakeNow = fakeNow.add(window - window ~/ 20);
        for (var i = 0; i < 40; i++) {
          if ((await savedPhases())['s1'] == 'running') break;
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'running'},
            reason: 'the re-armed timer completes the wall-clock window');

        clockSession.setEntries([('s1', 't', 'completedSuccess')]);
        await pumpEventQueue();
        expect(service.shown, hasLength(2));
      });
    });

    test('a clock step between the expiry reads re-arms one more check',
        () async {
      // Script the wall clock: while [script] is 0 it pins to one instant,
      // so the stopwatch's `since` is exactly that instant. Then the expiry
      // pre-check reads PAST the window while the evaluation's own read
      // lands half a window short. The short re-check must finish the
      // release without any frame.
      final base = DateTime.now();
      var script = 0;
      var reads = 0;
      DateTime? resumedAt;
      final clockHub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero,
          regressionHysteresis: window);
      final clockSession = FakeNotifiableSession('d1');
      addTearDown(clockHub.dispose);
      await withClock(Clock(() {
        if (script == 1) {
          reads++;
          return reads == 1
              // Expiry pre-check: strictly past the window (a zero
              // remainder would take the inner re-arm path instead).
              ? base.add(window + const Duration(milliseconds: 1))
              : base.add(window ~/ 2); // evaluation: held
        }
        if (script == 2) {
          // Resume real progress from the slewed instant.
          return base.add(window ~/ 2).add(DateTime.now().difference(resumedAt!));
        }
        return base; // pinned while the frames establish the stopwatch
      }), () async {
        clockHub.syncWith([clockSession]);
        await pumpEventQueue();

        clockSession.setEntries([('s1', 't', 'running')]);
        clockSession.setEntries([('s1', 't', 'completedSuccess')]);
        await pumpEventQueue();
        expect(service.shown, hasLength(1));

        clockSession.setEntries([('s1', 't', 'running')]);
        await pumpEventQueue();
        script = 1;
        await Future<void>.delayed(window + window ~/ 4);
        expect(await savedPhases(), {'s1': 'completedSuccess'},
            reason: 'the lagging evaluation holds the stopwatch');

        script = 2;
        resumedAt = DateTime.now();
        for (var i = 0; i < 40; i++) {
          if ((await savedPhases())['s1'] == 'running') break;
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        await pumpEventQueue();
        expect(await savedPhases(), {'s1': 'running'},
            reason: 'the re-check releases the stranded stopwatch');

        clockSession.setEntries([('s1', 't', 'completedSuccess')]);
        await pumpEventQueue();
        expect(service.shown, hasLength(2));
      });
    });

    test('dispose cancels a pending stopwatch expiry', () async {
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));

      session.setEntries([('s1', 't', 'running')]);
      await pumpEventQueue();
      expect(await savedPhases(), {'s1': 'completedSuccess'});

      hub.dispose();
      await Future<void>.delayed(window * 2);
      await pumpEventQueue();
      expect(service.shown, hasLength(1), reason: 'no late notice');
      expect(await savedPhases(), {'s1': 'completedSuccess'},
          reason: 'the cancelled timer writes nothing after dispose');
    });
  });

  group('dropped confirm rollback (resume catch-up)', () {
    late RecordingService service;
    late UiSettings ui;
    late NotificationHub hub;
    late FakeNotifiableSession session;

    /// Both durations real: the drop is produced by a running revert that
    /// the hysteresis KEEPS OFF the baseline — with a zero hold
    /// [_snapshotPhases] would revert the baseline on its own and the
    /// rollback under test would never run.
    const window = Duration(milliseconds: 50);
    const hold = Duration(seconds: 5);

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      service = RecordingService();
      ui = UiSettings();
      await ui.load();
      hub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: window,
          regressionHysteresis: hold);
      session = FakeNotifiableSession('d1');
      hub.syncWith([session]);
      // The first diff waits for the disk baseline read (design D3): let it
      // land, as the production frame cadence would.
      await pumpEventQueue();
    });

    tearDown(() => hub.dispose());

    /// The phases the hub last wrote to disk for d1.
    Future<Map<String, dynamic>> savedPhases() async {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('notify.taskPhases.d1');
      return raw == null
          ? {}
          : (jsonDecode(raw) as Map)['phases'] as Map<String, dynamic>;
    }

    /// The production shape of the freeze (layer 3): a terminal edge, then a
    /// running report inside its confirm window (stale desktop cache, sidecar
    /// hold, helper-turn blip) that the hysteresis keeps off the baseline.
    /// The window then expires on the still-running raw view and drops the
    /// edge.
    Future<void> dropEdge() async {
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'completedSuccess')]);
      session.setEntries([('s1', 't', 'running')]);
      expect(service.shown, isEmpty, reason: 'nothing before the window');
      await Future<void>.delayed(window * 4);
      expect(service.shown, isEmpty, reason: 'the edge was dropped');
    }

    test('T1 a dropped edge rewinds the baseline, so the next terminal frame '
        'notifies exactly once', () async {
      await dropEdge();
      expect(await savedPhases(), {'s1': 'running'},
          reason: 'the drop must not strand the baseline on the terminal');

      // The real completion lands after the revert: a fresh running→terminal
      // edge off the rewound baseline, not a silent terminal→terminal.
      session.setEntries([('s1', 't', 'completedSuccess')]);
      await Future<void>.delayed(window * 4);

      expect(service.shown, hasLength(1));
      expect(service.shown.single.$3, '任务完成');
    });

    test('T2 a late terminal frame after a background gap notifies once',
        () async {
      await dropEdge();

      // No frames while the app sits in the background: the resumed pull is
      // the next thing the hub sees (the layer-3 catch-up main path).
      await Future<void>.delayed(const Duration(milliseconds: 50));
      session.setEntries([('s1', 't', 'completedSuccess')]);
      await Future<void>.delayed(window * 4);

      expect(service.shown, hasLength(1));
      expect(service.shown.single.$4, 't');
    });

    test('T8 the rolled-back phase is the one that lands on disk', () async {
      await dropEdge();
      expect(await savedPhases(), {'s1': 'running'},
          reason: 'drop rewinds the persisted baseline too');

      // A no-op frame afterwards must not re-baseline it anywhere else: the
      // disk copy keeps saying running, so a process death still resumes the
      // catch-up from the rewound phase.
      session.setEntries([('s1', 't', 'running')]);
      await pumpEventQueue();
      expect(await savedPhases(), {'s1': 'running'});
    });

    test('a vanished task (still == null) does not resurrect a baseline row',
        () async {
      session.setEntries([('s1', 't', 'running')]);
      session.setEntries([('s1', 't', 'completedSuccess')]);
      // The row leaves the merged view before the window expires (deleted,
      // archived out): there is nothing to notify about and nothing to
      // rewind either.
      session.setEntries(const []);
      await Future<void>.delayed(window * 4);

      expect(service.shown, isEmpty);
      // The drop itself wrote nothing back (still == null is not a
      // rewind); the completedSuccess entry that IS here is the edge
      // frame's own baseline write, kept as a tombstone by the union
      // snapshot — a vanished row's baseline is no longer wiped (the
      // 2026-11-08 flap-burst fix).
      expect(await savedPhases(), {'s1': 'completedSuccess'},
          reason: 'a dropped edge of a vanished row writes nothing back');
    });
  });

  group('runtime newcomer terminal rows (background-created tasks)', () {
    late RecordingService service;
    late UiSettings ui;
    late NotificationHub hub;
    late FakeNotifiableSession session;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      service = RecordingService();
      ui = UiSettings();
      await ui.load();
      hub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero,
          regressionHysteresis: Duration.zero);
      session = FakeNotifiableSession('d1');
      hub.syncWith([session]);
      // The first diff waits for the disk baseline read (design D3): let it
      // land, as the production frame cadence would.
      await pumpEventQueue();
    });

    tearDown(() => hub.dispose());

    /// A relay overview row as workspace-list-updated delivers it.
    /// [updatedAt] defaults to now so the row reads as a completion inside
    /// the catch-up window; pass an older stamp to model history.
    Map<String, dynamic> relayTask(String id, String title, String status,
            {int? updatedAt}) =>
        {
          'taskId': id,
          'title': title,
          'workspacePath': '/repo/beta',
          'workspaceIdentity': 'beta',
          'displayStatus': status,
          'updatedAt': updatedAt ?? DateTime.now().millisecondsSinceEpoch,
        };

    test('T3 a table that lands as history stays silent, a row added after '
        'it notifies', () async {
      // The resume pull's first whole table: tasks that had finished before
      // the app came back are history, not newcomers.
      session.setRelayTasks([
        relayTask('old', '旧任务一', 'completed'),
        relayTask('older', '旧任务二', 'error'),
      ]);
      await pumpEventQueue();
      expect(service.shown, isEmpty, reason: 'cold-start table stays silent');

      // A task created AND finished while the app was in the background first
      // shows up past that baseline: runtime-new, so it notifies.
      session.setRelayTasks([
        relayTask('old', '旧任务一', 'completed'),
        relayTask('older', '旧任务二', 'error'),
        relayTask('fresh', '后台新任务', 'completed'),
      ]);
      await pumpEventQueue();

      expect(service.shown, hasLength(1));
      expect(service.shown.single.$3, '任务完成');
      expect(service.shown.single.$4, '后台新任务');
    });

    test('T4 a cold start over a terminal-only table still replays nothing',
        () async {
      // AC6 hard gate: no disk snapshot, the whole table terminal — the
      // first diff must not read a single row as a newcomer.
      session.setRelayTasks([
        relayTask('a', '甲', 'completed'),
        relayTask('b', '乙', 'completed'),
        relayTask('c', '丙', 'error'),
      ]);
      await pumpEventQueue();

      expect(service.shown, isEmpty);
    });

    test('T5 a terminal newcomer outside the catch-up window stays silent',
        () async {
      // The 2026-11-26 02:34 residue: a baseline rebuilt after the 12h ttl
      // missed a days-old session, and the resume pull turned it into a
      // fresh notice. Age is the row's own last activity.
      session.setRelayTasks([relayTask('hist', '历史任务', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      final old = DateTime.now().millisecondsSinceEpoch -
          const Duration(hours: 2).inMilliseconds;
      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('old', '昨天的任务', 'completed', updatedAt: old),
      ]);
      await pumpEventQueue();

      expect(service.shown, isEmpty,
          reason: 'a completion outside the window is history, not catch-up');
    });

    test('a live-index frame beating the overview does not prime, so the '
        'overview history is not replayed', () async {
      // Cold-start ordering (3.16.2): the workspace subscription answers
      // before the channel task pull, so the first diff sees only the live
      // rows. Priming there would make every historical overview row look
      // runtime-new when the whole table lands (AC6 hard gate).
      session.setEntries([('live1', '活跃区旧任务', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      session.setRelayTasks([
        relayTask('h1', '历史一', 'completed'),
        relayTask('h2', '历史二', 'error'),
      ]);
      await pumpEventQueue();
      expect(service.shown, isEmpty,
          reason: 'a partial first diff must not prime the device');
    });

    test('a relabelled historical row does not become a newcomer', () async {
      session.setRelayTasks([relayTask('s1', '旧任务', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      // The baseline's de-dupe still owns known rows: only their phase
      // matters, not the title arriving late.
      session.setRelayTasks([relayTask('s1', '迟到标题', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);
    });

    test('a re-tracked device needs a fresh priming diff', () async {
      session.setRelayTasks([relayTask('old', '旧任务', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      // A handover untracks the device; the re-track starts a new baseline
      // generation, so the same historical table must stay silent again…
      hub.syncWith([]);
      hub.syncWith([session]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      // …and this sub-tick is the new priming diff: the unchanged table is
      // silent but the device is primed again.
      session.setRelayTasks([relayTask('old', '旧任务', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      // A genuinely new terminal row after that primed diff notifies.
      session.setRelayTasks([
        relayTask('old', '旧任务', 'completed'),
        relayTask('new', '交接后完成', 'completed'),
      ]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$4, '交接后完成');
    });
  });

  group('catch-up edges vs the sidecar re-arrival burst', () {
    late RecordingService service;
    late UiSettings ui;
    late NotificationHub hub;
    late FakeNotifiableSession session;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      service = RecordingService();
      ui = UiSettings();
      await ui.load();
      hub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero,
          regressionHysteresis: Duration.zero);
      session = FakeNotifiableSession('d1');
      hub.syncWith([session]);
      await pumpEventQueue();
    });

    tearDown(() => hub.dispose());

    /// A relay overview row as workspace-list-updated delivers it.
    /// [updatedAt] defaults to now so the row reads as a completion inside
    /// the catch-up window; pass an older stamp to model history.
    Map<String, dynamic> relayTask(String id, String title, String status,
            {int? updatedAt}) =>
        {
          'taskId': id,
          'title': title,
          'workspacePath': '/repo/beta',
          'workspaceIdentity': 'beta',
          'displayStatus': status,
          'updatedAt': updatedAt ?? DateTime.now().millisecondsSinceEpoch,
        };

    /// Primes the device over one historical relay row, which is what the
    /// catch-up edges need (see `_newcomerPrimed`).
    Future<void> prime() async {
      session.setRelayTasks([relayTask('hist', '历史任务', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);
    }

    test('a live overlay of an overview task keeps the anchor', () async {
      // The anchor is overview MEMBERSHIP, not the merged row's raw:
      // TaskDirectory's live overlay strips the relay origin fields
      // (_withRelayMeta inherits only pinned/unreadAt/lastError), so the
      // active workspace — where the live index always covers the task —
      // would lose catch-up edges exactly there (the 2026-11-08 acceptance
      // probe F: idle-start shown=0 on a live-covered row).
      await prime();

      // Sent, turn not yet running; the overview anchors it.
      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('tgt', '靶子任务', 'idle'),
      ]);
      await pumpEventQueue();
      expect(service.shown, isEmpty, reason: 'idle is not an event');

      // The live sessions-index starts covering the same id — the merge
      // drops the relay origin fields off the row, the anchor must not
      // follow them off.
      session.setEntries(const [('tgt', '靶子任务', 'idle')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      // The turn finished off-screen; the live row (still relay-anchored)
      // reports the terminal phase — the idle-start edge fires through the
      // overlay.
      session.setEntries(const [('tgt', '靶子任务', 'completedSuccess')]);
      await pumpEventQueue();

      expect(service.shown, hasLength(1));
      expect(service.shown.single.$3, '任务完成');
      expect(service.shown.single.$4, '靶子任务');
    });

    test('an idle start that finished outside the window stays silent',
        () async {
      await prime();
      final old = DateTime.now().millisecondsSinceEpoch -
          const Duration(hours: 2).inMilliseconds;

      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('slow', '慢任务', 'idle', updatedAt: old),
      ]);
      await pumpEventQueue();
      expect(service.shown, isEmpty, reason: 'idle is not an event');

      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('slow', '慢任务', 'completed', updatedAt: old),
      ]);
      await pumpEventQueue();

      expect(service.shown, isEmpty,
          reason: 'the running leg ended outside the catch-up window');
    });

    test('a row flapping out of the view and back never replays its '
        'terminal', () async {
      // The 2026-11-08 cold-start burst: a partial frame (subscription
      // swap / bridge rebuild) leaves the merged table momentarily missing
      // rows; the full table's return must not read them as newcomers.
      // The first diff carries the whole table, so it baselines silently
      // (unprimed) and primes the device.
      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('flap', '抖动任务', 'completed'),
      ]);
      await pumpEventQueue();
      expect(service.shown, isEmpty, reason: 'the first diff is unprimed');

      // The partial frame: 'flap' is gone from the table.
      session.setRelayTasks([relayTask('hist', '历史任务', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      // The full table returns — 'flap' comes back still terminal.
      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('flap', '抖动任务', 'completed'),
      ]);
      await pumpEventQueue();
      expect(service.shown, isEmpty,
          reason: 'the tombstone phase is terminal, terminal→terminal is '
              'not an edge');
    });

    test('a row that left running and returns terminal notifies', () async {
      // The resume-recovery shape under a view flap: the task was running,
      // a partial frame dropped it, and it returns finished — the running
      // tombstone makes the return the completion edge it really is.
      await prime();

      session.setRelayTasks([relayTask('tgt', '靶子任务', 'running')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty, reason: 'running is not an event');

      session.setRelayTasks([relayTask('hist', '历史任务', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('tgt', '靶子任务', 'completed'),
      ]);
      await pumpEventQueue();

      expect(service.shown, hasLength(1));
      expect(service.shown.single.$4, '靶子任务');
    });

    test('sidecar terminal rows that re-arrive after priming notify nothing',
        () async {
      await prime();

      // The 2026-11-08 acceptance burst: a reconnect re-arrives the sidecar
      // snapshots of the other workspaces, whose old terminal conversations
      // carry no relay row (they are not in the overview baseline) and thus
      // no `workspacePath`. 37 notices on one resume came from exactly this.
      session.setEntries([
        for (var i = 0; i < 12; i++) ('side$i', '旧会话 $i', 'completedSuccess'),
        ('sideErr', '旧失败会话', 'error'),
      ]);
      await pumpEventQueue();

      expect(service.shown, isEmpty,
          reason: 'unanchored terminal rows are history, not newcomers');
    });

    test('an idle-start completion notifies once after priming, and stays '
        'silent on a cold start', () async {
      await prime();

      // The target was sent and the app went to the background within the
      // 3s window, so `idle` is the last phase the baseline learned; the
      // turn then ran to completion off-screen.
      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('tgt', '靶子任务', 'idle'),
      ]);
      await pumpEventQueue();
      expect(service.shown, isEmpty, reason: 'idle is not an event');

      // Back to the foreground: the resume pull reports the terminal phase.
      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('tgt', '靶子任务', 'completed'),
      ]);
      await pumpEventQueue();

      expect(service.shown, hasLength(1));
      expect(service.shown.single.$3, '任务完成');
      expect(service.shown.single.$4, '靶子任务');

      // Still terminal on the next frame: the baseline already moved, so no
      // second notice (the idle-start edge de-dupes like every other edge).
      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('tgt', '靶子任务', 'completed'),
      ]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
    });

    test('the same idle→terminal step is silent when the device was never '
        'primed', () async {
      // A cold start whose disk baseline already knew the task as `idle`
      // (killed right after sending the target). The restore supplies the
      // phase, and the FIRST diff is still unprimed — the idle-start edge must
      // not fire on it, or every restart would replay a stale completion.
      SharedPreferences.setMockInitialValues({
        'notify.taskPhases.d1': jsonEncode({
          'ts': DateTime.now().millisecondsSinceEpoch,
          'phases': {'tgt': 'idle'},
        }),
      });
      final coldHub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero,
          regressionHysteresis: Duration.zero);
      final cold = FakeNotifiableSession('d1');
      coldHub.syncWith([cold]);
      await pumpEventQueue();

      // The overview's first frame reports the terminal phase. The row IS
      // relay-anchored, so only the unprimed diff keeps it silent.
      cold.setRelayTasks([relayTask('tgt', '靶子任务', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty,
          reason: 'the catch-up edges need a primed baseline');

      // That frame primed the device: a new terminal row after it notifies,
      // proving the silence came from the unprimed diff and not from a
      // device that can never prime.
      cold.setRelayTasks([
        relayTask('tgt', '靶子任务', 'completed'),
        relayTask('late', '后来的任务', 'completed'),
      ]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$4, '后来的任务');
      coldHub.dispose();
    });
  });

  group('restore gate (first diff waits for the disk baseline)', () {
    late RecordingService service;
    late UiSettings ui;

    setUp(() {
      service = RecordingService();
      ui = UiSettings();
    });

    int nowMs() => DateTime.now().millisecondsSinceEpoch;

    /// Raw payload exactly as [PhaseSnapshotStore.save] writes it.
    String snapshot(int ts, Map<String, String> phases) =>
        jsonEncode({'ts': ts, 'phases': phases});

    test('T5 a snapshot running baseline survives the first-frame race and '
        'reports the completion once', () async {
      // The production race: a list frame lands while the prefs read is
      // still in flight. Before the gate that frame pre-baselined the table
      // and the restore self-discarded — one lost notice.
      SharedPreferences.setMockInitialValues({
        'notify.taskPhases.d3': snapshot(nowMs(), {'s3': 'running'}),
      });
      final hub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero);
      final session = FakeNotifiableSession('d3');
      hub.syncWith([session]);

      // The frame arrives ahead of the restore: gated, not baselined.
      session.setEntries([('s3', '重启前在跑', 'completedSuccess')]);
      expect(service.shown, isEmpty);

      // The read lands and adopts the snapshot, opening the gate; the next
      // frame (the session re-notifies at high frequency) diffs against the
      // restored running baseline.
      await pumpEventQueue();
      session.setEntries([('s3', '重启前在跑', 'completedSuccess')]);
      await pumpEventQueue();

      expect(service.shown, hasLength(1));
      expect(service.shown.single.$4, '重启前在跑');
      hub.dispose();
    });

    test('T5 an absent snapshot still opens the gate and cold-starts silently',
        () async {
      SharedPreferences.setMockInitialValues({});
      final hub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero);
      final session = FakeNotifiableSession('d3');
      hub.syncWith([session]);

      // Nothing to restore: the dropped frame must not become a notice, and
      // the replayed frame is a first sight, so it is history.
      session.setEntries([('s3', '旧任务', 'completedSuccess')]);
      await pumpEventQueue();
      session.setEntries([('s3', '旧任务', 'completedSuccess')]);
      await pumpEventQueue();

      expect(service.shown, isEmpty, reason: 'a cold start replays nothing');
      hub.dispose();
    });

    test('T6 a handover re-track adopts the snapshot, so a completion in the '
        'gap is caught up', () async {
      SharedPreferences.setMockInitialValues({});
      final hub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero);
      final session = FakeNotifiableSession('d3');
      hub.syncWith([session]);
      await pumpEventQueue();

      // The task is running when the WebView handover untracks the device;
      // the baseline reaches the disk and the untrack keeps the key.
      session.setEntries([('s3', '交接中完成', 'running')]);
      await pumpEventQueue();
      hub.syncWith(const []);
      await pumpEventQueue();

      // Suspended like the production link: the index is down, so nothing
      // touches the baseline while the task finishes in the gap.
      session.sessionsReady = false;
      session.setEntries([('s3', '交接中完成', 'completedSuccess')]);
      await pumpEventQueue();

      // The link comes back up before the hub re-tracks: the table already
      // reads terminal while the disk still says running. The pre-baseline
      // used to write that terminal on track and the restore then discarded
      // itself — the catch-up was lost right here.
      session.sessionsReady = true;
      hub.syncWith([session]);
      // The re-track frame is gated until the disk read lands.
      session.setEntries([('s3', '交接中完成', 'completedSuccess')]);
      expect(service.shown, isEmpty, reason: 'gated until the read lands');
      await pumpEventQueue();

      // Next frame against the adopted running baseline: a fresh edge.
      session.setEntries([('s3', '交接中完成', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$4, '交接中完成');
      hub.dispose();
    });
  });

  group('kill-and-restart catch-up (PhaseSnapshotStore)', () {
    late RecordingService service;
    late UiSettings ui;

    setUp(() {
      service = RecordingService();
      // Defaults (all switches on, zh-CN) are all these tests need, so the
      // settings never touch prefs and cannot fight the preset snapshot.
      ui = UiSettings();
    });

    int nowMs() => DateTime.now().millisecondsSinceEpoch;

    /// A timestamp just past the store's window (13h for the 12h ttl).
    int staleMs() =>
        nowMs() -
        PhaseSnapshotStore.ttl.inMilliseconds -
        const Duration(hours: 1).inMilliseconds;

    /// Raw payload exactly as [PhaseSnapshotStore.save] writes it.
    String snapshot(int ts, Map<String, String> phases) =>
        jsonEncode({'ts': ts, 'phases': phases});

    /// Tracks a session whose index subscription has not opened yet (the
    /// production state at track time) and lets the disk restore land before
    /// any list frame can baseline silently instead.
    Future<NotificationHub> trackPending(FakeNotifiableSession session) async {
      final hub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero);
      hub.syncWith([session]);
      await pumpEventQueue();
      return hub;
    }

    test('a fresh running snapshot reports the completion after restart',
        () async {
      SharedPreferences.setMockInitialValues({
        'notify.taskPhases.d1': snapshot(nowMs(), {'s1': 'running'}),
      });
      final session = FakeNotifiableSession('d1', sessionsReady: false);
      final hub = await trackPending(session);

      // First list frame after the restart: the task finished while we were
      // gone, and the disk baseline is what makes the edge visible.
      session.sessionsReady = true;
      session.setEntries([('s1', '修复登录', 'completedSuccess')]);
      await pumpEventQueue();

      expect(service.shown, hasLength(1));
      final (channel, _, title, body, payload) = service.shown.single;
      expect(channel, NotifyChannel.tasks);
      expect(title, '任务完成');
      expect(body, '修复登录');
      expect(payload, {
        'type': 'task',
        'deviceId': 'd1',
        'sessionId': 's1',
        'title': '修复登录',
      });
      hub.dispose();
    });

    test('a snapshot past the 12h window stays silent', () async {
      expect(PhaseSnapshotStore.ttl, const Duration(hours: 12));
      SharedPreferences.setMockInitialValues({
        'notify.taskPhases.d1': snapshot(staleMs(), {'s1': 'running'}),
      });
      final session = FakeNotifiableSession('d1', sessionsReady: false);
      final hub = await trackPending(session);

      session.sessionsReady = true;
      session.setEntries([('s1', '旧任务', 'completedSuccess')]);
      await pumpEventQueue();

      expect(service.shown, isEmpty,
          reason: 'a stale snapshot cold-starts silently, as before');
      hub.dispose();
    });

    test('an empty store baselines silently too', () async {
      SharedPreferences.setMockInitialValues({});
      final session = FakeNotifiableSession('d1', sessionsReady: false);
      final hub = await trackPending(session);

      session.sessionsReady = true;
      session.setEntries([('s1', '重启前完成的旧任务', 'completedSuccess')]);
      await pumpEventQueue();

      expect(service.shown, isEmpty, reason: 'nothing to restore');
      hub.dispose();
    });

    test('start() sweeps expired keys and keeps fresh ones', () async {
      final fresh = snapshot(nowMs(), {'s1': 'running'});
      final stale = snapshot(staleMs(), {'s2': 'running'});
      SharedPreferences.setMockInitialValues({
        'notify.taskPhases.d1': fresh,
        'notify.taskPhases.d2': stale,
      });

      final hub = NotificationHub(
          service: service, ui: ui, deviceLabelOf: (id) => 'my-device');
      hub.start();
      await pumpEventQueue();

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('notify.taskPhases.d1'), fresh);
      expect(prefs.containsKey('notify.taskPhases.d2'), isFalse);
      hub.dispose();
    });
  });

  group('startup sync gate (cold-start silence)', () {
    late RecordingService service;
    late UiSettings ui;
    late NotificationHub hub;
    late FakeNotifiableSession session;
    late int processStartMs;

    /// Tracks a device whose session has NOT settled its cold-start sync:
    /// the hub must arm the fallback and keep the gate closed.
    Future<void> boot({
      Duration primeTimeout = const Duration(seconds: 30),
    }) async {
      SharedPreferences.setMockInitialValues({});
      service = RecordingService();
      ui = UiSettings();
      await ui.load();
      // The floor handed to the rules: everything a sample row stamps AFTER
      // this instant is launch-time activity, not pre-launch history.
      processStartMs = DateTime.now().millisecondsSinceEpoch;
      hub = NotificationHub(
          service: service,
          ui: ui,
          deviceLabelOf: (id) => 'my-device',
          taskConfirmWindow: Duration.zero,
          regressionHysteresis: Duration.zero,
          startupPrimeTimeout: primeTimeout,
          processStartedAtMs: processStartMs);
      session = FakeNotifiableSession('d1')..startupSyncSettled = false;
      hub.syncWith([session]);
      await pumpEventQueue();
    }

    tearDown(() => hub.dispose());

    /// A relay overview row as workspace-list-updated delivers it.
    Map<String, dynamic> relayTask(String id, String title, String status,
            {int? updatedAt}) =>
        {
          'taskId': id,
          'title': title,
          'workspacePath': '/repo/beta',
          'workspaceIdentity': 'beta',
          'displayStatus': status,
          'updatedAt': updatedAt ?? DateTime.now().millisecondsSinceEpoch,
        };

    test('the widened overview and the late sidecar snapshot stay silent '
        'before the gate opens (AC1)', () async {
      await boot();
      // The first whole table (bootstrap leg) baselines silently; the gate
      // is closed, so it cannot prime the catch-up edges either.
      session.setRelayTasks([relayTask('old', '旧任务一', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      // AC1: the project-mapping round widens the scopes. The added rows
      // finished AFTER the process started, i.e. inside R2's 1h window —
      // only the closed startup gate can keep them silent.
      session.setRelayTasks([
        relayTask('old', '旧任务一', 'completed'),
        relayTask('wider-1', '变宽后的历史一', 'completed'),
        relayTask('wider-2', '变宽后的历史二', 'error'),
      ]);
      await pumpEventQueue();
      expect(service.shown, isEmpty,
          reason: 'a pre-settle widened table replays no history');

      // The default workspace's sidecar snapshot lands last; its terminal
      // rows are history (unanchored), and the gate is still closed.
      session.setEntries([('side', '边路旧会话', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);
      expect(hub.debugStartupGateOpen('d1'), isFalse);
    });

    test('after settling, an in-window newcomer notifies and an older one '
        'stays silent (AC2, R2 intact)', () async {
      await boot();
      session.setRelayTasks([relayTask('hist', '历史任务', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      // The session's sync sources settled: this frame opens the gate and
      // primes the catch-up edges over the already-non-empty overview.
      session.startupSyncSettled = true;
      session.notifyListeners();
      await pumpEventQueue();
      expect(hub.debugStartupGateOpen('d1'), isTrue);

      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('fresh', '一小时内的新任务', 'completed'),
      ]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$4, '一小时内的新任务');

      // Outside the window the same shape stays silent (the R2 bound).
      final old = DateTime.now().millisecondsSinceEpoch -
          const Duration(hours: 2).inMilliseconds;
      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('fresh', '一小时内的新任务', 'completed'),
        relayTask('stale', '两小时前的任务', 'completed', updatedAt: old),
      ]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
    });

    test('an injected short fallback opens the gate without the settled '
        'signal (AC4)', () async {
      await boot(primeTimeout: const Duration(milliseconds: 30));
      session.setRelayTasks([relayTask('hist', '历史任务', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);
      expect(hub.debugStartupGateOpen('d1'), isFalse);
      expect(hub.debugStartupGateArmed('d1'), isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(hub.debugStartupGateOpen('d1'), isTrue);
      expect(hub.debugStartupGateArmed('d1'), isFalse,
          reason: 'the fallback disarms itself when it opens the gate');

      // The first frame after the fallback primes the catch-up edges; the
      // next in-window newcomer notifies (the edge never stays stuck).
      session.setRelayTasks([relayTask('hist', '历史任务', 'completed')]);
      await pumpEventQueue();
      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('after', '兜底后的新任务', 'completed'),
      ]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$4, '兜底后的新任务');
    });

    test('a task the baseline saw running still notifies on completion '
        'while the gate is closed (AC3)', () async {
      await boot();
      session.setRelayTasks([relayTask('run', '启动期在跑的任务', 'running')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      session.setRelayTasks([relayTask('run', '启动期在跑的任务', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$3, '任务完成');
    });

    test('the error→completedSuccess correction is silent until the gate '
        'opens, then ignores the catch-up window (AC5)', () async {
      await boot();
      // Baseline the row as error while the gate is closed.
      session.setRelayTasks([relayTask('c1', '纠正任务', 'error')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      session.setRelayTasks([relayTask('c1', '纠正任务', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty,
          reason: 'cold-start corrections are history, not news');

      session.startupSyncSettled = true;
      session.notifyListeners();
      await pumpEventQueue();
      expect(hub.debugStartupGateOpen('d1'), isTrue);

      // Re-arm the error edge and land the completion OUTSIDE the 1h
      // window: the restored correction edge must not be window-bounded.
      final old = DateTime.now().millisecondsSinceEpoch -
          const Duration(hours: 3).inMilliseconds;
      session.setRelayTasks([
        relayTask('c1', '纠正任务', 'error', updatedAt: old),
      ]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      session.setRelayTasks([
        relayTask('c1', '纠正任务', 'completed', updatedAt: old),
      ]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$3, '任务完成');
    });

    test('a live-index-only device restores the correction edge after the '
        'fallback (AC5)', () async {
      await boot(primeTimeout: const Duration(milliseconds: 30));
      session.setEntries([('l1', '只有实时索引的任务', 'error')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      // Still inside the cold-start window: the correction is suppressed.
      session.setEntries([('l1', '只有实时索引的任务', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(hub.debugStartupGateOpen('d1'), isTrue,
          reason: 'no overview ever lands; the fallback owns the gate');

      session.setEntries([('l1', '只有实时索引的任务', 'error')]);
      await pumpEventQueue();
      session.setEntries([('l1', '只有实时索引的任务', 'completedSuccess')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$3, '任务完成');
    });

    test('a completion before the process started stays silent even after '
        'the fallback (the catch-up floor)', () async {
      await boot(primeTimeout: const Duration(milliseconds: 30));
      session.setRelayTasks([relayTask('hist', '历史任务', 'completed')]);
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(hub.debugStartupGateOpen('d1'), isTrue);

      // Prime over the current table.
      session.setRelayTasks([relayTask('hist', '历史任务', 'completed')]);
      await pumpEventQueue();

      // Finished shortly BEFORE this process started but still inside the
      // 1h window: the floor, not the window, keeps it silent.
      final beforeLaunch =
          processStartMs - const Duration(minutes: 30).inMilliseconds;
      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('pre', '启动前完成的会话', 'completed',
            updatedAt: beforeLaunch),
      ]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      // Control: the same shape finished after launch notifies.
      session.setRelayTasks([
        relayTask('hist', '历史任务', 'completed'),
        relayTask('pre', '启动前完成的会话', 'completed',
            updatedAt: beforeLaunch),
        relayTask('post', '启动后完成的会话', 'completed'),
      ]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$4, '启动后完成的会话');
    });

    test('untrack and dispose clear the fallback timers', () async {
      await boot(primeTimeout: const Duration(seconds: 30));
      expect(hub.debugStartupGateArmed('d1'), isTrue);

      hub.syncWith([]);
      expect(hub.debugStartupGateArmed('d1'), isFalse);
      expect(hub.debugStartupGateOpen('d1'), isFalse);

      final second = FakeNotifiableSession('d2')..startupSyncSettled = false;
      hub.syncWith([second]);
      expect(hub.debugStartupGateArmed('d2'), isTrue);
      hub.dispose();
      expect(hub.debugStartupGateArmed('d2'), isFalse);
      expect(hub.debugStartupGateOpen('d2'), isFalse);
    });
    test('a correction carried by the settling frame baselines; the next '
        'frame notifies', () async {
      await boot();
      // Baseline the row as error while the gate is closed.
      session.setRelayTasks([relayTask('c2', '落定帧纠错', 'error')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);

      // The settle notification arrives WITH the correction in the same
      // frame: the diff runs before the gate opens, so this edge is
      // baselined silently and only the following frame's edge is news.
      session.startupSyncSettled = true;
      session.setRelayTasks([relayTask('c2', '落定帧纠错', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty,
          reason: 'the settling frame diffs before the gate opens');
      expect(hub.debugStartupGateOpen('d1'), isTrue);

      // Re-arm the error edge and land the correction on the next frame.
      session.setRelayTasks([relayTask('c2', '落定帧纠错', 'error')]);
      await pumpEventQueue();
      expect(service.shown, isEmpty);
      session.setRelayTasks([relayTask('c2', '落定帧纠错', 'completed')]);
      await pumpEventQueue();
      expect(service.shown, hasLength(1));
      expect(service.shown.single.$3, '任务完成');
    });
  });
}
