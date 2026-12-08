// Widget tests for the workflow run detail page (design 11-03 §4 + the
// 11-24 controls): section rendering for a live run, terminal states,
// mirror + snapshot merge, display-only snapshots, evicted runs, empty
// hints, live delta refresh, the port-less read-only guarantee, and the R1
// cancel / resume / settings controls with the R2 fallback reads.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/i18n/lexicon.dart';
import 'package:zgo/protocol/conversation_state.dart';
import 'package:zgo/ui/chat/timeline.dart';
import 'package:zgo/ui/chat/workflow_run_page.dart';
import 'package:zgo/ui/model_option_field.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';

import '../../helpers/chat_role_fakes.dart';
import '../../protocol/workflow_fixtures.dart';

Widget wrap(Widget child, {String locale = 'zh-CN'}) => MaterialApp(
  theme: buildDarkTheme(),
  builder: (context, child) => UiSettingsProvider(
    settings: UiSettings()..locale = locale,
    child: child!,
  ),
  home: child,
);

ConversationState stateWith({List<Map<String, dynamic>> runs = const []}) =>
    ConversationState()..workflowRuns = WorkflowRuns(runs: runs);

/// The model selector's option values, in list order.
List<String> modelOptionValues(WidgetTester tester) => tester
    .widget<ModelOptionField>(find.byType(ModelOptionField))
    .directOptions!
    .map((o) => o.value)
    .toList();

/// Tall surface so every section of the page is laid out (ListView only
/// mounts its visible children).
void useTallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(1000, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// 360dp phone surface: the narrowest supported layout, where the settings
/// sheet's two-button concurrency suffix must not overflow.
void usePhoneSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(360, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

String runIdOf(Map<String, dynamic> run) => '${run['runId']}';

/// Resolved copy for the default zh-CN locale (the page reads the lexicon).
String zh(String key, [List<String> args = const []]) =>
    trByKeyP('zh-CN', key, args);

/// Copy prefix of the header concurrency label with a blank argument —
/// presence/absence probes for the chip (the full finished string is
/// asserted separately wherever the value matters).
String zhConcurrencyLabelPrefix() =>
    zh('chat.workflowRun.concurrencyLabel', ['']);

/// Same for the cooldown suffix: the chip joins the two parts with ` · `.
String zhConcurrencyCooldownPrefix() =>
    zh('chat.workflowRun.concurrencyCooldown', ['']);

/// Whether the header concurrency chip's 1s cooldown ticker is armed.
bool coolingTickerArmed(WidgetTester tester) =>
    (tester.state<State<WorkflowRunPage>>(find.byType(WorkflowRunPage))
            as dynamic)
        .cooldownTickerArmed as bool;

/// Pumps a running run whose header chip is inside a live 60s cooldown and
/// asserts the precondition shared by the disarm-path cases: the hint is on
/// screen and the 1s ticker is armed. Returns the page's state.
Future<ConversationState> pumpCoolingRun(
  WidgetTester tester, {
  Map<String, dynamic>? display,
}) async {
  useTallSurface(tester);
  final run = workflowRunFixture()
    ..['concurrency'] = <String, dynamic>{
      'cap': 4,
      'ceiling': 14,
      'limit': 12,
      'cooldownMs': 60000,
    };
  final state = stateWith(runs: [run]);
  await tester.pumpWidget(
    wrap(
      WorkflowRunPage(
        state: state,
        runId: runIdOf(run),
        display: display,
        clock: () => DateTime.fromMillisecondsSinceEpoch(1793700000000),
      ),
    ),
  );
  expect(
    find.textContaining(zhConcurrencyCooldownPrefix()),
    findsOneWidget,
    reason: 'precondition: the cooldown hint is on screen',
  );
  expect(
    coolingTickerArmed(tester),
    isTrue,
    reason: 'precondition: the 1s ticker is armed',
  );
  return state;
}

/// Status chips live in the header Wrap; scoping keeps them distinct from the
/// agent state label (a completed run and a done agent both read 已完成).
Finder statusChip(String key) => find.descendant(
  of: find.byType(Wrap).first,
  matching: find.text(zh(key)),
);

/// AppBar action buttons only; a whole-page IconButton count would also pick
/// up the host route's back button in a normally pushed page.
Finder appBarIconButtons() => find.descendant(
  of: find.byType(AppBar),
  matching: find.byType(IconButton),
);

/// Left edge of the AppBar action carrying [tooltip] (the IconButton wraps
/// the Tooltip), used to lock the left-to-right action order.
double appBarActionDx(WidgetTester tester, String tooltip) =>
    tester.getTopLeft(
      find.ancestor(
        of: find.byTooltip(tooltip),
        matching: find.byType(IconButton),
      ),
    ).dx;

/// Opens the settings sheet's model field and taps the row whose model name
/// is [value]'s model half (list rows show the model name alone; the
/// provider rides the subtitle).
Future<void> pickModel(WidgetTester tester, String value) async {
  final idx = value.indexOf('/');
  final model = idx > 0 ? value.substring(idx + 1) : value;
  await tester.tap(find.byType(ModelOptionField));
  await tester.pumpAndSettle();
  await tester.tap(
    find.descendant(of: find.byType(ListView), matching: find.text(model)),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('running run renders status/progress/questions/phases/agents/'
      'artifacts/reports and the elapsed meta', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final state = stateWith(runs: [run]);

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: state,
          runId: runIdOf(run),
          workStartedAt: 60000,
          workEndedAt: 125000,
        ),
      ),
    );

    // AppBar fallback title + live status chip + elapsed/tokens meta.
    expect(find.text(zh('chat.workflowDetail.titleFallback')), findsOneWidget);
    expect(find.text(zh('chat.workflowCard.status.running')), findsOneWidget);
    expect(find.textContaining('已工作 1 分 5 秒'), findsOneWidget);
    // Task 12-04 R1/R2: the fixture's effective cap equals the default
    // ceiling, so the header carries no concurrency item at all (the old
    // constant 「并发 14」 meta is gone).
    expect(
      find.textContaining(zh('chat.workflowDetail.health.concurrency', ['14'])),
      findsNothing,
    );
    expect(
      find.text(zh('chat.workflowRun.concurrencyLabel', ['14'])),
      findsNothing,
    );

    // Progress (mirror projection: 2 settled of 6 total).
    expect(find.text(zh('chat.workflowDetail.progress')), findsOneWidget);
    expect(find.text(zh('chat.workflowCard.steps', ['2', '6'])), findsOneWidget);

    // Pending questions are read-only and carry the desktop hint.
    expect(
      find.text(zh('chat.workflowDetail.section.questions')),
      findsOneWidget,
    );
    expect(find.text('主色使用哪一版？'), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.questionReadonly')), findsOneWidget);

    // Phase rows; the live run's second phase is the current one.
    // (The exact phase names also head each actor's meta line, hence
    // `findsWidgets`.)
    expect(find.text(zh('chat.workflowDetail.section.phases')), findsOneWidget);
    expect(find.text('勘察现有界面'), findsWidgets);
    expect(find.text('落地品牌'), findsWidgets);
    expect(
      find.textContaining(zh('chat.workflowDetail.phaseState.current')),
      findsOneWidget,
    );

    // Agent roster (the pending-question card repeats its actor name).
    expect(find.text(zh('chat.workflowDetail.section.agents')), findsOneWidget);
    expect(find.text('设计架构师'), findsWidgets);
    expect(find.text('品牌与主题'), findsWidgets);

    // Artifact chips and report previews.
    expect(
      find.text(zh('chat.workflowDetail.section.artifacts')),
      findsOneWidget,
    );
    expect(find.text('改造进度'), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.section.reports')), findsOneWidget);
    expect(find.text('设计规格：…'), findsOneWidget);

    // No snapshot → no logs/health sections and no snapshot badge.
    expect(find.text(zh('chat.workflowDetail.section.logs')), findsNothing);
    expect(find.text(zh('chat.workflowDetail.section.health')), findsNothing);
    expect(
      find.textContaining(zh('chat.workflowDetail.snapshotOnly')),
      findsNothing,
    );

    // Expanding a phase renders its node rows (mirror nodes only).
    await tester.tap(find.text('勘察现有界面').first);
    await tester.pumpAndSettle();
    expect(
      find.textContaining(zh('chat.workflowDetail.nodeKind.ask')),
      findsOneWidget,
    );
    expect(find.text('盘点现有页面'), findsOneWidget);
    expect(
      find.textContaining(zh('chat.workflowDetail.outcome.ok')),
      findsOneWidget,
    );
  });

  testWidgets('completed / errored / stopped terminal states', (tester) async {
    useTallSurface(tester);

    // completed: mirror status + snapshot result/logs.
    final completed = workflowRunFixture(status: 'completed');
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [completed]),
          runId: runIdOf(completed),
          display: workflowGetRunDisplayFixture(),
        ),
      ),
    );
    expect(statusChip('chat.workflowCard.status.completed'), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.section.result')), findsOneWidget);
    expect(find.textContaining('日计 UI 改造已落地'), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.section.logs')), findsOneWidget);
    expect(find.textContaining('node-settled ask#2'), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.section.error')), findsNothing);
    expect(find.text(zh('chat.workflowDetail.truncated')), findsOneWidget);

    // errored: snapshot error plus failure counters.
    final errored = workflowRunFixture(status: 'errored');
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [errored]),
          runId: runIdOf(errored),
          display: workflowGetRunDisplayFixture(withError: true),
        ),
      ),
    );
    expect(find.text(zh('chat.workflowCard.status.errored')), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.section.error')), findsOneWidget);
    expect(find.text('model request failed'), findsOneWidget);
    expect(
      find.textContaining(zh('chat.workflowDetail.health.failures', ['3'])),
      findsOneWidget,
    );

    // stopped: stop reason chip and the no-result hint.
    final stopped = workflowRunFixture(status: 'stopped', stopReason: 'user');
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [stopped]),
          runId: runIdOf(stopped),
        ),
      ),
    );
    expect(find.text(zh('chat.workflowCard.status.stopped')), findsOneWidget);
    expect(
      find.text(zh('chat.workflowDetail.stopReason.user')),
      findsOneWidget,
    );
    expect(find.text(zh('chat.workflowDetail.noResult')), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.section.logs')), findsNothing);
  });

  testWidgets('mirror + snapshot merge keeps live status/actors and adds '
      'the snapshot rich fields', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture(status: 'running');
    final display = workflowGetRunDisplayFixture();

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          display: display,
        ),
      ),
    );

    // Live status wins over the snapshot's "completed".
    expect(find.text(zh('chat.workflowCard.status.running')), findsOneWidget);
    expect(statusChip('chat.workflowCard.status.completed'), findsNothing);

    // Official display phases win over the mirror approximation: the
    // second phase reads done (snapshot) instead of current (mirror).
    expect(
      find.textContaining(zh('chat.workflowDetail.phaseState.current')),
      findsNothing,
    );

    // Actor status stays live: running mirror → executing; the snapshot's
    // done state only fills the other actor.
    expect(
      find.text(zh('chat.workflowDetail.agentState.executing')),
      findsOneWidget,
    );
    expect(
      find.text(zh('chat.workflowDetail.agentState.done')),
      findsOneWidget,
    );

    // Snapshot-only rich fields: steps/tokens/instructions + logs/health/
    // result/truncated. Both snapshot subagents carry step counts.
    expect(
      find.textContaining('步已完成'),
      findsNWidgets(2),
    );
    expect(find.text('改主题'), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.section.logs')), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.section.health')), findsOneWidget);
    expect(
      find.textContaining(zh('chat.workflowDetail.health.cached', ['1'])),
      findsOneWidget,
    );
    expect(find.textContaining('日计 UI 改造已落地'), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.truncated')), findsOneWidget);
  });

  testWidgets('display-only snapshot shows the badge, age and no mirror '
      'sections', (tester) async {
    useTallSurface(tester);
    final display = workflowGetRunDisplayFixture();

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(),
          runId: '${display['runId']}',
          display: display,
        ),
      ),
    );

    // Snapshot badge with the real relative age of generatedAt; the label
    // backs the AppBar title.
    final context = tester.element(find.byType(WorkflowRunPage));
    expect(find.text('日计 UI 改造'), findsOneWidget);
    expect(
      find.text(
        '${zh('chat.workflowDetail.snapshotOnly')} · '
        '${zh('chat.workflowDetail.snapshotAge', [
          relativeTime(context, display['generatedAt'] as int),
        ])}',
      ),
      findsOneWidget,
    );

    // Snapshot fallbacks: phase windows give the elapsed span (earliest
    // enteredAt → latest exitedAt) and usage.spentTokens backs the tokens
    // line (the mirror is absent).
    expect(find.textContaining('已工作 35 分 18 秒'), findsOneWidget);
    final spentTokens = (display['usage'] as Map)['spentTokens'] as int;
    expect(
      find.textContaining(
        zh('chat.workflowCard.tokens', [compactTokens(context, spentTokens)]),
      ),
      findsOneWidget,
    );

    // Snapshot counters replace the missing mirror progress bar.
    expect(find.text(zh('chat.workflowDetail.progress')), findsOneWidget);
    expect(
      find.textContaining(zh('chat.workflowCard.nodesObserved', ['55'])),
      findsOneWidget,
    );

    // Snapshot phases render as plain rows (no nodes), the roster from the
    // snapshot, and the snapshot-only log/health/result sections.
    expect(find.text('勘察现有界面'), findsOneWidget);
    expect(find.text('设计架构师'), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.section.logs')), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.section.health')), findsOneWidget);
    expect(find.textContaining('日计 UI 改造已落地'), findsOneWidget);

    // No mirror questions, health says they are known → no section.
    expect(find.text(zh('chat.workflowDetail.section.questions')), findsNothing);
  });

  testWidgets('snapshot chips, unknown questions and wait causes render', (
    tester,
  ) async {
    useTallSurface(tester);
    final base = workflowGetRunDisplayFixture();
    final subagents = [
      for (final subagent in base['subagents'] as List)
        Map<String, dynamic>.from(subagent as Map),
    ];
    subagents[0]['waitCause'] = 'slot';
    final health = Map<String, dynamic>.from(base['health'] as Map)
      ..['pendingQuestionsKnown'] = false
      ..['stalledSince'] = 1793703708202;
    final display = <String, dynamic>{
      ...base,
      'possiblyInterrupted': true,
      'subagents': subagents,
      'health': health,
    };

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(),
          runId: '${display['runId']}',
          display: display,
        ),
      ),
    );

    // Status-header chip.
    expect(
      statusChip('chat.workflowDetail.possiblyInterrupted'),
      findsOneWidget,
    );

    // No mirror roster → the snapshot's health flag decides.
    expect(
      find.text(zh('chat.workflowDetail.section.questions')),
      findsOneWidget,
    );
    expect(
      find.text(zh('chat.workflowDetail.questionsUnknown')),
      findsOneWidget,
    );

    // Display wait causes on the roster: slot on actor#1 (injected) and
    // backoff on actor#2 (fixture 5000ms → 5s).
    expect(
      find.textContaining(zh('chat.workflowDetail.agentWaitingSlot')),
      findsOneWidget,
    );
    expect(
      find.textContaining(zh('chat.workflowDetail.agentBackoff', ['5'])),
      findsOneWidget,
    );

    // Stalled health reads as「上次进展：<relative time>」.
    final context = tester.element(find.byType(WorkflowRunPage));
    expect(
      find.textContaining(
        zh('chat.workflowDetail.health.stalled', [
          relativeTime(context, 1793703708202),
        ]),
      ),
      findsOneWidget,
    );
  });

  testWidgets('evicted run without a snapshot is unavailable', (tester) async {
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(),
          runId: 'dwfrun-missing',
          title: '已移除的运行',
        ),
      ),
    );
    expect(find.text('已移除的运行'), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.notInSession')), findsOneWidget);
  });

  testWidgets('a live-removed run without a snapshot falls back to the '
      'unavailable page', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture(status: 'running');
    final state = stateWith(runs: [run]);

    await tester.pumpWidget(
      wrap(WorkflowRunPage(state: state, runId: runIdOf(run))),
    );
    expect(find.text(zh('chat.workflowCard.status.running')), findsOneWidget);

    // `workflowRun.removed` arrives: the mirror drops the run.
    state.workflowRuns = const WorkflowRuns();
    state.notifyListeners();
    await tester.pump();

    expect(find.text(zh('chat.workflowDetail.notInSession')), findsOneWidget);
    expect(find.text(zh('chat.workflowCard.status.running')), findsNothing);
  });

  testWidgets('a live-removed run with a snapshot keeps the snapshot page '
      'and badge', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture(status: 'running');
    final display = workflowGetRunDisplayFixture();
    final state = stateWith(runs: [run]);

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: state,
          runId: runIdOf(run),
          display: display,
        ),
      ),
    );
    expect(find.text(zh('chat.workflowCard.status.running')), findsOneWidget);
    expect(
      find.textContaining(zh('chat.workflowDetail.snapshotOnly')),
      findsNothing,
    );

    state.workflowRuns = const WorkflowRuns();
    state.notifyListeners();
    await tester.pump();

    // The snapshot carries the run; the page stays with the badge and the
    // snapshot's status.
    expect(
      find.textContaining(zh('chat.workflowDetail.snapshotOnly')),
      findsWidgets,
    );
    expect(statusChip('chat.workflowCard.status.completed'), findsOneWidget);
    expect(find.text(zh('chat.workflowCard.status.running')), findsNothing);
    expect(find.text(zh('chat.workflowDetail.notInSession')), findsNothing);
  });

  testWidgets('empty run shows the short no-phases/no-agents hints', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = <String, dynamic>{'runId': 'r-empty', 'status': 'running'};

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(state: stateWith(runs: [run]), runId: 'r-empty'),
      ),
    );
    expect(find.text(zh('chat.workflowDetail.noPhases')), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.noAgents')), findsOneWidget);
    expect(find.text(zh('chat.workflowDetail.noResult')), findsOneWidget);
  });

  testWidgets('page exposes no write affordance: no stop/resume/answer/'
      'artifact-open buttons', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture()..['resumable'] = true;

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          display: workflowGetRunDisplayFixture(),
        ),
      ),
    );

    // Resumable renders as a read-only chip, never a button.
    expect(find.text(zh('chat.workflowDetail.resumable')), findsOneWidget);

    expect(
      find.byWidgetPredicate((widget) => widget is ButtonStyleButton),
      findsNothing,
    );
    expect(find.byType(IconButton), findsNothing);
    expect(find.byType(FloatingActionButton), findsNothing);

    // The question card and artifact chips have no tap target.
    expect(
      find.ancestor(
        of: find.text('主色使用哪一版？'),
        matching: find.byType(InkWell),
      ),
      findsNothing,
    );
    expect(
      find.ancestor(
        of: find.text('改造进度'),
        matching: find.byType(InkWell),
      ),
      findsNothing,
    );
    expect(
      find.ancestor(
        of: find.text('改造进度'),
        matching: find.byType(GestureDetector),
      ),
      findsNothing,
    );
  });

  testWidgets('a live delta refreshes the page through ListenableBuilder', (
    tester,
  ) async {
    useTallSurface(tester);
    final state = stateWith(runs: [workflowRunFixture()]);
    final runId = '${workflowRunFixture()['runId']}';

    await tester.pumpWidget(
      wrap(WorkflowRunPage(state: state, runId: runId)),
    );
    expect(find.text(zh('chat.workflowCard.status.running')), findsOneWidget);

    state.workflowRuns = WorkflowRuns(
      runs: [workflowRunFixture(status: 'completed')],
    );
    state.notifyListeners();
    await tester.pump();

    expect(statusChip('chat.workflowCard.status.completed'), findsOneWidget);
    expect(find.text(zh('chat.workflowCard.status.running')), findsNothing);
  });

  // ------------------------------------------------- R1 controls / R2 reads

  testWidgets('en-US renders the control copy from the _en table', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
        ),
        locale: 'en-US',
      ),
    );

    expect(find.byTooltip('Stop run'), findsOneWidget);
    expect(find.byTooltip('Configure workflow'), findsOneWidget);

    // The settings sheet locks the English copy too.
    await tester.tap(find.byTooltip('Configure workflow'));
    await tester.pumpAndSettle();
    expect(find.text('Max concurrency'), findsOneWidget);
    expect(find.text('Subagent model'), findsOneWidget);
    expect(find.text('Save'), findsOneWidget);
  });

  testWidgets('a running run offers 停止运行 behind a confirm dialog', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );

    expect(find.byTooltip(zh('chat.workflowRun.cancel')), findsOneWidget);
    expect(find.byTooltip(zh('chat.workflowRun.resume')), findsNothing);

    await tester.tap(find.byTooltip(zh('chat.workflowRun.cancel')));
    await tester.pumpAndSettle();
    // Confirm dialog: the stop hint explains resumability.
    expect(
      find.text(zh('chat.workflowRun.cancelConfirmBody')),
      findsOneWidget,
    );
    expect(recording.calls.where((c) => c.$1 == 'cancelBackgroundWork'),
        isEmpty);

    await tester.tap(find.widgetWithText(FilledButton,
        zh('chat.workflowRun.cancel')));
    await tester.pumpAndSettle();

    // workId is the runId (official 4.0.0 convention).
    final cancel = recording.calls
        .where((c) => c.$1 == 'cancelBackgroundWork')
        .single;
    expect(cancel.$2, ['s1', runIdOf(run)]);
  });

  testWidgets(' dismissing the confirm dialog sends nothing', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.cancel')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, zh('common.cancel')));
    await tester.pumpAndSettle();

    expect(
      recording.calls.where((c) => c.$1 == 'cancelBackgroundWork'),
      isEmpty,
    );
  });

  testWidgets('a resumable run offers 恢复运行 and sends workId', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture(status: 'stopped', stopReason: 'user')
      ..['resumable'] = true;
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );

    expect(find.byTooltip(zh('chat.workflowRun.resume')), findsOneWidget);
    expect(find.byTooltip(zh('chat.workflowRun.cancel')), findsNothing);

    await tester.tap(find.byTooltip(zh('chat.workflowRun.resume')));
    await tester.pump();

    final resume = recording.calls
        .where((c) => c.$1 == 'resumeWorkflowRun')
        .single;
    expect(resume.$2, ['s1', runIdOf(run), null]);
  });

  testWidgets('a stopped-not-superseded run is resumable without the wire '
      'flag; a superseded one is not', (tester) async {
    useTallSurface(tester);
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    final stopped =
        workflowRunFixture(status: 'stopped', stopReason: 'interrupted');
    final superseded = workflowRunFixture(status: 'stopped')
      ..['stopReason'] = 'superseded';

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [stopped]),
          runId: runIdOf(stopped),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );
    expect(find.byTooltip(zh('chat.workflowRun.resume')), findsOneWidget);

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [superseded]),
          runId: runIdOf(superseded),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );
    expect(find.byTooltip(zh('chat.workflowRun.resume')), findsNothing);
  });

  testWidgets('settings sheet clamps concurrency to at least 1 and sends the '
      'amend payload', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => ['provider/model-a'],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    expect(
      find.text(zh('chat.workflowRun.settingsTitle')),
      findsOneWidget,
      reason: 'only the sheet title carries the copy (the AppBar entry is '
          'an icon button)',
    );

    // Empty concurrency is rejected with the min-1 copy.
    final limitField = find.byType(TextField).first;
    await tester.enterText(limitField, '0');
    await tester.pump();
    await tester.tap(find.text(zh('common.save')));
    await tester.pump();
    expect(find.text(zh('chat.workflowRun.concurrencyMin')), findsOneWidget);
    expect(
      recording.calls.where((c) => c.$1 == 'amendWorkflowRunSettings'),
      isEmpty,
    );

    // The decrement control floors at 1.
    await tester.enterText(limitField, '1');
    await tester.tap(
      find.byTooltip(zh('chat.workflowRun.concurrencyDown')),
    );
    await tester.pump();
    expect(tester.widget<TextField>(limitField).controller!.text, '1');

    // A valid value + picked model saves the changed fields only.
    await tester.enterText(limitField, '3');
    await pickModel(tester, 'provider/model-a');
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();

    final amend = recording.calls
        .where((c) => c.$1 == 'amendWorkflowRunSettings')
        .single;
    expect(amend.$2, ['s1', runIdOf(run), 'provider/model-a', 3, false]);
  });

  testWidgets('the concurrency stepper drives the draft and the amend '
      'payload', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => ['provider/model-a'],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    final limitField = find.byType(TextField).first;
    // The fixture's limit is 14: the stepper edits the draft one step at a
    // time.
    expect(tester.widget<TextField>(limitField).controller!.text, '14');

    await tester.tap(find.byTooltip(zh('chat.workflowRun.concurrencyUp')));
    await tester.pump();
    expect(tester.widget<TextField>(limitField).controller!.text, '15');

    await tester.tap(find.byTooltip(zh('chat.workflowRun.concurrencyDown')));
    await tester.pump();
    expect(tester.widget<TextField>(limitField).controller!.text, '14');

    await tester.tap(find.byTooltip(zh('chat.workflowRun.concurrencyUp')));
    await tester.pump();
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();

    final amend = recording.calls
        .where((c) => c.$1 == 'amendWorkflowRunSettings')
        .single;
    expect(amend.$2, ['s1', runIdOf(run), null, 15, false]);
  });

  testWidgets('settings sheet degrades to manual model input when the '
      'catalog is empty', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    // No current subagent model either: the explicit no-catalog hint shows
    // and the manual field starts empty.
    run.remove('subagentModel');
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => const [],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    expect(find.text(zh('chat.workflowRun.modelManual')), findsOneWidget);
    expect(find.byType(ModelOptionField), findsNothing);

    final limitField = find.byType(TextField).first;
    await tester.enterText(limitField, '2');
    final modelField = find.byType(TextField).last;
    await tester.enterText(modelField, 'manual/model');
    await tester.pump();
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();

    final amend = recording.calls
        .where((c) => c.$1 == 'amendWorkflowRunSettings')
        .single;
    expect(amend.$2, ['s1', runIdOf(run), 'manual/model', 2, false]);
  });

  testWidgets('an empty catalog degrades to manual input even when the run '
      'already has a model', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    // The run keeps its subagent model: the catalog alone decides the branch.
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => const [],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    // Manual field prefilled with the run's current model; no selector.
    expect(find.byType(ModelOptionField), findsNothing);
    final modelField = find.byType(TextField).last;
    expect(tester.widget<TextField>(modelField).controller!.text,
        'provider/model-x');

    // A typed model replaces the current one; only subagentModel ships.
    await tester.enterText(modelField, 'manual/other');
    await tester.pump();
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();

    final amend = recording.calls
        .where((c) => c.$1 == 'amendWorkflowRunSettings')
        .single;
    expect(amend.$2, ['s1', runIdOf(run), 'manual/other', null, false]);
  });

  testWidgets('a current model missing from the catalog still shows in the '
      'selector', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    // The catalog lacks the run's current model (provider/model-x): the
    // selector still shows it as the selected value instead of labelling the
    // untouched draft "session model".
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => ['provider/model-a'],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    final field = tester.widget<ModelOptionField>(
      find.byType(ModelOptionField),
    );
    expect(field.value, 'provider/model-x');
    expect(
      field.directOptions!.map((o) => o.value),
      ['provider/model-x', 'provider/model-a'],
    );
    final save = find.text(zh('common.save'));
    final button = tester.widget<ButtonStyleButton>(
      find.ancestor(of: save, matching: find.bySubtype<ButtonStyleButton>()),
    );
    expect(button.onPressed, isNull, reason: 'an untouched draft is no change');
  });

  testWidgets('a catalog with duplicate, padded and blank entries is cleaned '
      'before the selector', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    // The desktop catalog can repeat models (the built-in provider page saves
    // the model list verbatim), so the sheet cleans it: trimmed, blanks
    // dropped, duplicates removed in arrival order.
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => [
            'provider/model-a',
            ' provider/model-b ',
            'provider/model-a',
            '',
          ],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    final field = tester.widget<ModelOptionField>(
      find.byType(ModelOptionField),
    );
    expect(field.directOptions!.map((o) => o.value), [
      'provider/model-x',
      'provider/model-a',
      'provider/model-b',
    ]);

    // The list holds exactly one row for the repeated model.
    await tester.tap(find.byType(ModelOptionField));
    await tester.pumpAndSettle();
    expect(find.text('model-a'), findsOneWidget);
    await tester.tap(find.text('model-a'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<ModelOptionField>(find.byType(ModelOptionField)).value,
      'provider/model-a',
    );

    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();
    final amend = recording.calls
        .where((c) => c.$1 == 'amendWorkflowRunSettings')
        .single;
    expect(amend.$2, ['s1', runIdOf(run), 'provider/model-a', null, false]);
  });

  testWidgets('a catalog of blank entries alone degrades to manual input', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    // Entries that clean down to nothing leave no dropdown options, so the
    // sheet behaves like an empty catalog and prefills the current model.
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => ['', '  '],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    expect(find.byType(ModelOptionField), findsNothing);
    expect(find.text(zh('chat.workflowRun.modelManual')), findsOneWidget);
    final modelField = find.byType(TextField).last;
    expect(
      tester.widget<TextField>(modelField).controller!.text,
      'provider/model-x',
    );
  });

  testWidgets('a completed run offers no controls', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture(status: 'completed');
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );
    expect(find.byTooltip(zh('chat.workflowRun.cancel')), findsNothing);
    expect(find.byTooltip(zh('chat.workflowRun.resume')), findsNothing);
    expect(find.byTooltip(zh('chat.workflowRun.settings')), findsNothing);
  });

  testWidgets('a display-only snapshot without a mirror run offers no '
      'controls', (tester) async {
    useTallSurface(tester);
    final display = workflowGetRunDisplayFixture()
      ..['status'] = 'running';
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    // The read answers nothing: the run is gone from the session too.
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(),
          runId: '${display['runId']}',
          display: display,
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byTooltip(zh('chat.workflowRun.cancel')), findsNothing);
    expect(find.byTooltip(zh('chat.workflowRun.settings')), findsNothing);
  });

  testWidgets('capability flips hide an already-open page\'s controls in '
      'place', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );
    expect(find.byTooltip(zh('chat.workflowRun.cancel')), findsOneWidget);
    expect(find.byTooltip(zh('chat.workflowRun.settings')), findsOneWidget);

    // The desktop refuses the command: the state latch flips and notifies;
    // the port listener repaints the open page.
    conversation.workflowCancelSupported = false;
    conversation.notifyListeners();
    await tester.pump();

    expect(find.byTooltip(zh('chat.workflowRun.cancel')), findsNothing);
    expect(find.byTooltip(zh('chat.workflowRun.settings')), findsOneWidget);
  });

  testWidgets('a rejected cancel ack surfaces the official not_running copy', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    conversation.cancelBackgroundWorkResults.add(const {
      'status': 'rejected',
      'reasonCode': 'fault.command.backgroundWorkCancelRejected.not_running',
    });
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.cancel')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton,
        zh('chat.workflowRun.cancel')));
    await tester.pumpAndSettle();

    expect(
      find.text(zh('chat.workflowRun.rejection.cancel.not_running')),
      findsOneWidget,
    );
  });

  testWidgets('a capability-unsupported ack shows the unsupported copy', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    conversation.cancelBackgroundWorkResults.add(const {
      'status': 'rejected',
      'reasonCode': 'fault.command.capabilityUnsupported',
    });
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.cancel')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton,
        zh('chat.workflowRun.cancel')));
    await tester.pumpAndSettle();

    expect(
      find.text(zh('chat.workflowRun.rejection.cancel.unsupported')),
      findsOneWidget,
    );
  });

  testWidgets('an unknown rejection code falls back to generic with the code', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    conversation.cancelBackgroundWorkResults.add(const {
      'status': 'rejected',
      'reasonCode': 'fault.command.backgroundWorkCancelRejected.mystery',
    });
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.cancel')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton,
        zh('chat.workflowRun.cancel')));
    await tester.pumpAndSettle();

    expect(
      find.text(zh('chat.workflowRun.rejection.cancel.generic', [
        'fault.command.backgroundWorkCancelRejected.mystery',
      ])),
      findsOneWidget,
    );
  });

  testWidgets('double-tapping resume sends exactly one command', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture(status: 'stopped', stopReason: 'user')
      ..['resumable'] = true;
    final recording = RecordingCalls();
    final conversation = _GatedResumeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );

    // Two taps with no pump in between: the widget tree has not rebuilt yet,
    // so the second tap still hits the same (still-enabled) callback. The
    // local `_busy` guard set by the first tap is what swallows it.
    final resumeButton = tester.widget<IconButton>(
      find.ancestor(
        of: find.byTooltip(zh('chat.workflowRun.resume')),
        matching: find.byType(IconButton),
      ),
    );
    expect(resumeButton.onPressed, isNotNull);
    await tester.tap(find.byTooltip(zh('chat.workflowRun.resume')));
    await tester.tap(find.byTooltip(zh('chat.workflowRun.resume')));
    expect(
      recording.calls.where((c) => c.$1 == 'resumeWorkflowRun').length,
      0,
    );
    conversation.gate.complete();
    await tester.pumpAndSettle();
    // Exactly one command despite the double tap.
    expect(
      recording.calls.where((c) => c.$1 == 'resumeWorkflowRun').length,
      1,
    );
  });

  testWidgets('a command in flight disables every AppBar action', (
    tester,
  ) async {
    useTallSurface(tester);
    // Running + resumable shows all three actions at once.
    final run = workflowRunFixture()..['resumable'] = true;
    final recording = RecordingCalls();
    final conversation = _GatedResumeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );
    expect(appBarIconButtons(), findsNWidgets(3));

    await tester.tap(find.byTooltip(zh('chat.workflowRun.resume')));
    // One frame only: the ack is still parked on the gate, so every action
    // must already read as disabled.
    await tester.pump();
    for (final tooltip in [
      zh('chat.workflowRun.settings'),
      zh('chat.workflowRun.cancel'),
      zh('chat.workflowRun.resume'),
    ]) {
      final button = tester.widget<IconButton>(
        find.ancestor(
          of: find.byTooltip(tooltip),
          matching: find.byType(IconButton),
        ),
      );
      expect(button.onPressed, isNull, reason: tooltip);
    }

    conversation.gate.complete();
    await tester.pumpAndSettle();
    // The settled ack releases the gate: every action is live again.
    for (final tooltip in [
      zh('chat.workflowRun.settings'),
      zh('chat.workflowRun.cancel'),
      zh('chat.workflowRun.resume'),
    ]) {
      final button = tester.widget<IconButton>(
        find.ancestor(
          of: find.byTooltip(tooltip),
          matching: find.byType(IconButton),
        ),
      );
      expect(button.onPressed, isNotNull, reason: tooltip);
    }
  });

  testWidgets('no port keeps the page read-only', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture()..['resumable'] = true;
    await tester.pumpWidget(
      wrap(WorkflowRunPage(state: stateWith(runs: [run]), runId: runIdOf(run))),
    );
    expect(
      find.byWidgetPredicate((widget) => widget is ButtonStyleButton),
      findsNothing,
    );
    expect(find.byType(IconButton), findsNothing);
  });

  testWidgets('R2: a run missing from the mirror is backfilled by the list '
      'read', (tester) async {
    useTallSurface(tester);
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    final backfilled = workflowRunFixture(status: 'completed');
    conversation.workflowRunsResults.add([backfilled]);
    final state = ConversationState();

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: state,
          runId: runIdOf(backfilled),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );
    await tester.pumpAndSettle();

    // The run list read ran once and the page renders the completed run.
    final read = recording.calls
        .where((c) => c.$1 == 'conversationWorkflowRunsV4')
        .single;
    expect(read.$2, ['s1', 64]);
    expect(
      statusChip('chat.workflowCard.status.completed'),
      findsOneWidget,
    );
    expect(find.text(zh('chat.workflowDetail.notInSession')), findsNothing);
  });

  testWidgets('R2: artifacts missing from the mirror are read and rendered '
      'with versions.last.bytes', (tester) async {
    useTallSurface(tester);
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    final run = workflowRunFixture();
    // The mirror run carries no artifacts at all.
    run.remove('artifacts');
    conversation.workflowRunArtifactsResults.add([
      {
        'id': 'report',
        'kind': 'markdown',
        'title': '改造报告',
        'version': 2,
        'versions': [
          {'version': 1, 'bytes': 10},
          {'version': 2, 'bytes': 4096},
        ],
      },
    ]);

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );
    await tester.pumpAndSettle();

    final read = recording.calls
        .where((c) => c.$1 == 'conversationWorkflowRunArtifactsV4')
        .single;
    expect(read.$2, ['s1', runIdOf(run)]);
    expect(find.text('改造报告'), findsOneWidget);
    // bytes come from the last versions entry (official web `f4`) and ride
    // the chip's meta line together with the version label.
    expect(
      find.textContaining(zh('chat.workflowDetail.artifactBytes', ['4096'])),
      findsOneWidget,
    );
  });

  // ------------------------------------ rework: settings diff / consequence

  testWidgets('saving only a changed concurrency sends maxConcurrency alone', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => ['provider/model-a'],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    final limitField = find.byType(TextField).first;
    await tester.enterText(limitField, '5');
    await tester.pump();
    // Only the concurrency moved: the model stays omitted.
    expect(
      find.text(zh('chat.workflowRun.consequence.concurrencyLive')),
      findsOneWidget,
    );
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();

    final amend = recording.calls
        .where((c) => c.$1 == 'amendWorkflowRunSettings')
        .single;
    expect(amend.$2, ['s1', runIdOf(run), null, 5, false]);
  });

  testWidgets('saving only a changed model sends subagentModel alone', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => ['provider/model-a'],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    await pickModel(tester, 'provider/model-a');
    // A model change on a running run stops it and starts anew.
    expect(
      find.text(zh('chat.workflowRun.consequence.running')),
      findsOneWidget,
    );
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();

    final amend = recording.calls
        .where((c) => c.$1 == 'amendWorkflowRunSettings')
        .single;
    expect(amend.$2, ['s1', runIdOf(run), 'provider/model-a', null, false]);
  });

  testWidgets('choosing the session model on a run with a model sends '
      'useSessionModel', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => ['provider/model-a'],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ModelOptionField));
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh('chat.workflowRun.modelSession')).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();

    final amend = recording.calls
        .where((c) => c.$1 == 'amendWorkflowRunSettings')
        .single;
    // Explicit session-model choice: useSessionModel, no concrete model.
    expect(amend.$2, ['s1', runIdOf(run), null, null, true]);
  });

  // ------------------------------------------- task 12-05: leveled models

  /// A run whose wire model carries a `$level` suffix, with the settings
  /// sheet open and its catalog loaded.
  Future<Map<String, dynamic>> pumpLeveledSettings(
    WidgetTester tester, {
    required String model,
    required List<String> catalog,
    RecordingCalls? recording,
  }) async {
    useTallSurface(tester);
    final run = workflowRunFixture()..['subagentModel'] = model;
    final calls = recording ?? RecordingCalls();
    final conversation = FakeConversation(calls);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => catalog,
        ),
      ),
    );
    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    return run;
  }

  /// The settings sheet's Save button.
  ButtonStyleButton saveButton(WidgetTester tester) =>
      tester.widget<ButtonStyleButton>(
        find.ancestor(
          of: find.text(zh('common.save')),
          matching: find.bySubtype<ButtonStyleButton>(),
        ),
      );

  const leveledModel = 'account:zai-individual-coding-plan/GLM-5.4\$max';

  testWidgets('AC1: a leveled current model collapses to one unleveled row '
      'and label', (tester) async {
    await pumpLeveledSettings(
      tester,
      model: leveledModel,
      catalog: const [
        'account:zai-individual-coding-plan/GLM-5.4',
        'provider/model-a',
      ],
    );

    // Collapsed field: the model name, no level.
    expect(
      find.text('GLM-5.4'),
      findsOneWidget,
      reason: 'the collapsed field shows the model without the level',
    );
    expect(find.textContaining(r'$max'), findsNothing);

    await tester.tap(find.byType(ModelOptionField));
    await tester.pumpAndSettle();
    // One row for the model, and the catalog duplicate is not repeated.
    expect(
      find.descendant(
        of: find.byType(ListView),
        matching: find.text('GLM-5.4'),
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining(r'$max'),
      findsNothing,
      reason: 'neither the page nor the list shows the level',
    );
    expect(
      modelOptionValues(tester),
      [
        'account:zai-individual-coding-plan/GLM-5.4',
        'provider/model-a',
      ],
    );
  });

  testWidgets('AC2: a leveled current model missing from the catalog still '
      'leads the list without its level', (tester) async {
    await pumpLeveledSettings(
      tester,
      model: leveledModel,
      catalog: const ['provider/model-a'],
    );
    expect(find.text('GLM-5.4'), findsOneWidget);

    await tester.tap(find.byType(ModelOptionField));
    await tester.pumpAndSettle();
    expect(modelOptionValues(tester), [
      'account:zai-individual-coding-plan/GLM-5.4',
      'provider/model-a',
    ]);
    // The current model is the first model row, above the catalog one.
    expect(
      tester
          .getTopLeft(
            find.descendant(
              of: find.byType(ListView),
              matching: find.text('GLM-5.4'),
            ),
          )
          .dy,
      lessThan(
        tester
            .getTopLeft(
              find.descendant(
                of: find.byType(ListView),
                matching: find.text('model-a'),
              ),
            )
            .dy,
      ),
    );
  });

  testWidgets('AC3: picking another model and back to the leveled one leaves '
      'no change', (tester) async {
    final recording = RecordingCalls();
    await pumpLeveledSettings(
      tester,
      model: leveledModel,
      catalog: const [
        'account:zai-individual-coding-plan/GLM-5.4',
        'provider/model-a',
      ],
      recording: recording,
    );

    await pickModel(tester, 'provider/model-a');
    expect(
      find.text(zh('chat.workflowRun.consequence.running')),
      findsOneWidget,
    );
    await pickModel(tester, 'account:zai-individual-coding-plan/GLM-5.4');
    for (final key in const [
      'chat.workflowRun.consequence.concurrencyLive',
      'chat.workflowRun.consequence.pending',
      'chat.workflowRun.consequence.running',
      'chat.workflowRun.consequence.stopped',
      'chat.workflowRun.consequence.errored',
    ]) {
      expect(
        find.text(zh(key)),
        findsNothing,
        reason: 'back on the same model means no change: $key',
      );
    }
    expect(saveButton(tester).onPressed, isNull);
    // End to end: a tap on the disabled Save ships nothing.
    await tester.tap(find.text(zh('common.save')), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(
      recording.calls.where((c) => c.$1 == 'amendWorkflowRunSettings'),
      isEmpty,
    );
  });

  testWidgets('AC4: a concurrency change only on a reverted leveled model '
      'sends maxConcurrency alone', (tester) async {
    final recording = RecordingCalls();
    final run = await pumpLeveledSettings(
      tester,
      model: leveledModel,
      catalog: const [
        'account:zai-individual-coding-plan/GLM-5.4',
        'provider/model-a',
      ],
      recording: recording,
    );

    await pickModel(tester, 'provider/model-a');
    await pickModel(tester, 'account:zai-individual-coding-plan/GLM-5.4');
    await tester.enterText(find.byType(TextField).first, '5');
    await tester.pump();
    expect(
      find.text(zh('chat.workflowRun.consequence.concurrencyLive')),
      findsOneWidget,
    );
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();

    final amendments = recording.calls
        .where((c) => c.$1 == 'amendWorkflowRunSettings');
    expect(amendments.single.$2, ['s1', runIdOf(run), null, 5, false]);
  });

  testWidgets('AC5: a leveled third-party model keeps its provider subtitle '
      'and drops the level from the label', (tester) async {
    const thirdParty = 'magpie/auto/deepseek-v4.1-flash\$ultra';
    await pumpLeveledSettings(
      tester,
      model: thirdParty,
      catalog: const ['provider/model-a'],
    );

    // The label rule is timeline's: provider kept, level dropped (the
    // literal pins what that helper gives for this value).
    expect(modelValueLabelOf(thirdParty), 'magpie/auto/deepseek-v4.1-flash');
    expect(
      find.text(modelValueLabelOf(thirdParty)),
      findsOneWidget,
      reason: 'the collapsed field reads like modelValueLabelOf',
    );
    expect(find.textContaining(r'$ultra'), findsNothing);

    await tester.tap(find.byType(ModelOptionField));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(ListView),
        matching: find.text('auto/deepseek-v4.1-flash'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(ListView),
        matching: find.text('magpie'),
      ),
      findsOneWidget,
    );
    expect(modelOptionValues(tester), [
      'magpie/auto/deepseek-v4.1-flash',
      'provider/model-a',
    ]);
  });

  testWidgets('R3: the manual branch ignores a level-only edit on the leveled '
      'model', (tester) async {
    final recording = RecordingCalls();
    final run = await pumpLeveledSettings(
      tester,
      model: 'provider/model-x\$max',
      catalog: const [],
      recording: recording,
    );

    // Prefill drops the level; the manual field owns the whole value.
    final modelField = find.byType(TextField).last;
    expect(
      tester.widget<TextField>(modelField).controller!.text,
      'provider/model-x',
    );

    // The same model under another level is not a model change: Save stays
    // disabled and no consequence line explains the ignored level.
    await tester.enterText(modelField, 'provider/model-x\$high');
    await tester.pump();
    expect(saveButton(tester).onPressed, isNull);
    for (final key in const [
      'chat.workflowRun.consequence.concurrencyLive',
      'chat.workflowRun.consequence.pending',
      'chat.workflowRun.consequence.running',
      'chat.workflowRun.consequence.stopped',
      'chat.workflowRun.consequence.errored',
    ]) {
      expect(
        find.text(zh(key)),
        findsNothing,
        reason: 'a level-only edit is no change: $key',
      );
    }

    // Another model still saves, once, without the concurrency field.
    await tester.enterText(modelField, 'manual/other');
    await tester.pump();
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();
    final amendments = recording.calls
        .where((c) => c.$1 == 'amendWorkflowRunSettings');
    expect(
      amendments.single.$2,
      ['s1', runIdOf(run), 'manual/other', null, false],
    );
  });

  testWidgets('R1: a dollar sign leading the model half is not a level and '
      'survives', (tester) async {
    const dollarModel = 'provider/\$max';
    await pumpLeveledSettings(
      tester,
      model: dollarModel,
      catalog: const ['provider/model-a'],
    );
    expect(
      tester.widget<ModelOptionField>(find.byType(ModelOptionField)).value,
      dollarModel,
      reason: 'a \$ at index 0 is part of the model, not a suffix',
    );
    expect(modelOptionValues(tester), [dollarModel, 'provider/model-a']);
  });

  testWidgets('AC6: a leveled run still changes to a catalog model and to the '
      'session model', (tester) async {
    final recording = RecordingCalls();
    final run = await pumpLeveledSettings(
      tester,
      model: leveledModel,
      catalog: const [
        'account:zai-individual-coding-plan/GLM-5.4',
        'provider/model-a',
      ],
      recording: recording,
    );

    await pickModel(tester, 'provider/model-a');
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();
    final first = recording.calls
        .where((c) => c.$1 == 'amendWorkflowRunSettings')
        .single;
    expect(first.$2, ['s1', runIdOf(run), 'provider/model-a', null, false]);

    // A second opening of the sheet picks the session model.
    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ModelOptionField));
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh('chat.workflowRun.modelSession')).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();
    final amendments = recording.calls
        .where((c) => c.$1 == 'amendWorkflowRunSettings');
    expect(amendments, hasLength(2));
    expect(amendments.last.$2, ['s1', runIdOf(run), null, null, true]);
  });

  // ---------------------------------------------------------------
  // Task 12-04: the successor-run entries (§6 cases 1..11).
  // ---------------------------------------------------------------

  /// The page under test with a live port; [title] rides the page like the
  /// chat card's drill-in does.
  WorkflowRunPage successorPage(
    ConversationState state,
    String runId, {
    FakeConversation? conversation,
    String? title,
    Map<String, dynamic>? initialRun,
    Map<String, dynamic>? display,
    int? workStartedAt,
    int? workEndedAt,
  }) => WorkflowRunPage(
    state: state,
    runId: runId,
    title: title,
    initialRun: initialRun,
    display: display,
    workStartedAt: workStartedAt,
    workEndedAt: workEndedAt,
    conversation: conversation,
    sessionId: conversation == null ? null : 's1',
    loadAvailableModels: () async => ['provider/model-a', 'provider/model-b'],
  );

  /// The settings sheet save path: opens the sheet, changes the model and
  /// taps Save.
  Future<void> saveModelChange(WidgetTester tester) async {
    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    await pickModel(tester, 'provider/model-a');
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();
  }

  Future<void> pumpSettingsPage(
    WidgetTester tester, {
    required ConversationState state,
    required String runId,
    FakeConversation? conversation,
    String? title,
    Map<String, dynamic>? display,
    int? workStartedAt,
    int? workEndedAt,
  }) async {
    await tester.pumpWidget(
      wrap(
        successorPage(
          state,
          runId,
          conversation: conversation,
          title: title,
          display: display,
          workStartedAt: workStartedAt,
          workEndedAt: workEndedAt,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('§6-1: a different result.runId replaces the route with the '
      'successor (inherited title, null display and work bounds', (
    tester,
  ) async {
    useTallSurface(tester);
    final original = workflowRunFixture();
    // A successor stripped of the original's phases/actors: whatever the
    // page still shows cannot be the old run's data.
    final successor = workflowRunFixture(status: 'running')
      ..['runId'] = 'dwfrun-successor-1'
      ..['toolCallId'] = 'call-successor-1'
      ..['phases'] = <Map<String, dynamic>>[]
      ..['phaseNames'] = <String>[]
      ..['actors'] = <Map<String, dynamic>>[]
      ..['nodes'] = <Map<String, dynamic>>[];
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    conversation.amendWorkflowRunSettingsResults.add({
      'status': 'accepted',
      'result': {'runId': 'dwfrun-successor-1', 'toolCallId': 'call-succ'},
    });
    final state = stateWith(runs: [original, successor]);

    // The OLD page carries a snapshot and work bounds, so the explicit nulls
    // have something to lose: with nulls on the old page the null assertions
    // below hold even when the new page inherits them (check round 1).
    await pumpSettingsPage(
      tester,
      state: state,
      runId: runIdOf(original),
      conversation: conversation,
      title: '十二城市英文短文',
      display: workflowGetRunDisplayFixture(),
      workStartedAt: 60000,
      workEndedAt: 125000,
    );
    // Positive control: the old run's elapsed span and snapshot are on
    // screen before the switch.
    expect(find.textContaining('已工作 1 分 5 秒'), findsOneWidget);
    expect(find.textContaining('日计 UI 改造已落地'), findsOneWidget);
    await saveModelChange(tester);

    // The old route is gone (pushReplacement) and the new page carries the
    // successor's identity.
    final pages = tester.widgetList<WorkflowRunPage>(
      find.byType(WorkflowRunPage),
    );
    expect(pages, hasLength(1));
    final next = pages.single;
    expect(next.runId, 'dwfrun-successor-1');
    expect(next.title, '十二城市英文短文');
    expect(next.display, isNull);
    expect(next.workStartedAt, isNull);
    expect(next.workEndedAt, isNull);
    // The successor renders as running — no old-run phases, snapshot or
    // elapsed meta.
    expect(find.text(zh('chat.workflowCard.status.running')), findsOneWidget);
    expect(find.text('勘察现有界面'), findsNothing);
    expect(find.textContaining('已工作'), findsNothing);
    expect(find.textContaining('日计 UI 改造已落地'), findsNothing);
    expect(find.text(zh('chat.workflowDetail.section.logs')), findsNothing);
  });

  testWidgets('§6-2: an equal result.runId keeps the current page', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    conversation.amendWorkflowRunSettingsResults.add({
      'status': 'accepted',
      'result': {'runId': runIdOf(run), 'toolCallId': 'call-succ'},
    });
    final state = stateWith(runs: [run]);

    await pumpSettingsPage(
      tester,
      state: state,
      runId: runIdOf(run),
      conversation: conversation,
    );
    await saveModelChange(tester);

    final pages = tester.widgetList<WorkflowRunPage>(
      find.byType(WorkflowRunPage),
    );
    expect(pages, hasLength(1));
    expect(pages.single.runId, runIdOf(run));
    expect(recording.calls.where((c) => c.$1 == 'conversationWorkflowRunsV4'),
        isEmpty, reason: 'a same-run ack needs no list pre-read');
  });

  testWidgets('§6-3: a rejected ack keeps the page and surfaces the reason', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    conversation.amendWorkflowRunSettingsResults.add({
      'status': 'rejected',
      'reasonCode': 'fault.command.workflowRunSettingsRejected.not_configurable',
    });
    final state = stateWith(runs: [run]);

    await pumpSettingsPage(
      tester,
      state: state,
      runId: runIdOf(run),
      conversation: conversation,
    );
    await saveModelChange(tester);

    expect(
      find.text(
        zh('chat.workflowRun.rejection.settings.not_configurable'),
      ),
      findsOneWidget,
    );
    expect(tester.widget<WorkflowRunPage>(
      find.byType(WorkflowRunPage),
    ).runId, runIdOf(run));
    expect(recording.calls.where((c) => c.$1 == 'conversationWorkflowRunsV4'),
        isEmpty);
  });

  testWidgets('§6-4: an accepted ack without result or with a blank runId '
      'keeps the page', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    // First save: no result member at all.
    conversation.amendWorkflowRunSettingsResults.add({
      'status': 'accepted',
    });
    final state = stateWith(runs: [run]);

    await pumpSettingsPage(
      tester,
      state: state,
      runId: runIdOf(run),
      conversation: conversation,
    );
    await saveModelChange(tester);
    expect(tester.widget<WorkflowRunPage>(
      find.byType(WorkflowRunPage),
    ).runId, runIdOf(run));

    // Second save: a result map whose runId is blank — no blank page.
    conversation.amendWorkflowRunSettingsResults.add({
      'status': 'accepted',
      'result': {'runId': '   '},
    });
    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    await pickModel(tester, 'provider/model-b');
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();

    expect(tester.widget<WorkflowRunPage>(
      find.byType(WorkflowRunPage),
    ).runId, runIdOf(run));
    expect(find.byType(WorkflowRunPage), findsOneWidget);
    expect(
      find.text(
        zh('chat.workflowDetail.notInSession'),
      ),
      findsNothing,
    );
    expect(recording.calls.where((c) => c.$1 == 'conversationWorkflowRunsV4'),
        isEmpty);
  });

  testWidgets('§6-5: an unmirrored successor is pre-read and handed over as '
      'initialRun so the header never flashes empty', (tester) async {
    useTallSurface(tester);
    final original = workflowRunFixture();
    final successor = workflowRunFixture(status: 'running')
      ..['runId'] = 'dwfrun-successor-2'
      ..['toolCallId'] = 'call-successor-2';
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    conversation.amendWorkflowRunSettingsResults.add({
      'status': 'accepted',
      'result': {'runId': 'dwfrun-successor-2'},
    });
    conversation.workflowRunsResults.add([successor]);
    // The mirror still lacks the successor at ack time.
    final state = stateWith(runs: [original]);

    await pumpSettingsPage(
      tester,
      state: state,
      runId: runIdOf(original),
      conversation: conversation,
      title: '新运行标题',
    );
    await saveModelChange(tester);

    final read = recording.calls
        .where((c) => c.$1 == 'conversationWorkflowRunsV4')
        .single;
    expect(read.$2, ['s1', 64]);
    final page = tester.widget<WorkflowRunPage>(
      find.byType(WorkflowRunPage),
    );
    expect(page.runId, 'dwfrun-successor-2');
    expect(page.initialRun, isNotNull);
    expect(page.initialRun!['runId'], 'dwfrun-successor-2');
    // The handed-over run renders immediately (no empty state).
    expect(find.text(zh('chat.workflowDetail.notInSession')), findsNothing);
    expect(find.text(zh('chat.workflowCard.status.running')), findsOneWidget);
  });

  testWidgets('§6-6: an empty list read still replaces; the page shows the '
      'existing empty state', (tester) async {
    useTallSurface(tester);
    final original = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    conversation.amendWorkflowRunSettingsResults.add({
      'status': 'accepted',
      'result': {'runId': 'dwfrun-successor-3'},
    });
    // workflowRunsResults empty → the fake answers an empty list.
    final state = stateWith(runs: [original]);

    await pumpSettingsPage(
      tester,
      state: state,
      runId: runIdOf(original),
      conversation: conversation,
    );
    await saveModelChange(tester);

    final page = tester.widget<WorkflowRunPage>(
      find.byType(WorkflowRunPage),
    );
    expect(page.runId, 'dwfrun-successor-3');
    expect(page.initialRun, isNull);
    expect(
      find.text(zh('chat.workflowDetail.notInSession')),
      findsOneWidget,
    );
  });

  testWidgets('§6-7: a page handed an initialRun does not re-read the run '
      'list', (tester) async {
    useTallSurface(tester);
    final successor = workflowRunFixture(status: 'running');
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    // The full list deliberately holds a run: any read would be recorded.
    conversation.workflowRunsResults.add([successor]);
    final state = ConversationState();

    await tester.pumpWidget(
      wrap(
        successorPage(
          state,
          runIdOf(successor),
          conversation: conversation,
          initialRun: successor,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(recording.calls.where((c) => c.$1 == 'conversationWorkflowRunsV4'),
        isEmpty, reason: 'initialRun already paid that read');
    expect(find.text(zh('chat.workflowCard.status.running')), findsOneWidget);
  });

  testWidgets('§6-8: a superseded run shows the successor entry and opens '
      'it with the successor name', (tester) async {
    useTallSurface(tester);
    final original = workflowRunFixture(status: 'stopped')
      ..['supersededBy'] = 'dwfrun-successor-4';
    final successor = workflowRunFixture(status: 'running')
      ..['runId'] = 'dwfrun-successor-4'
      ..['toolCallId'] = 'call-successor-4';
    // The control turn that launched the successor names it (the wire puts
    // the name on `workflowLaunch`; _openRun resolves through it).
    final launchRow = {
      'rowId': 3,
      'kind': 'turnHeader',
      'state': 'completedSuccess',
      'workflowLaunch': {
        'runId': 'dwfrun-successor-4',
        'toolCallId': 'call-successor-4',
        'name': '后继运行四号',
      },
    };
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    final state = stateWith(runs: [original, successor])..rows = [launchRow];

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: state,
          runId: runIdOf(original),
          conversation: conversation,
          sessionId: 's1',
          title: '十二城市英文短文',
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(zh('chat.workflowRun.openSuccessor')), findsOneWidget);
    // §6-12: the entry itself adds neither IconButton nor ButtonStyleButton
    // (existing page tests count those), and its chevron is a plain Icon.
    final openLabel = find.text(zh('chat.workflowRun.openSuccessor'));
    // The entry's own Semantics node is the subtree root (nearest ancestor:
    // find.ancestor yields nearest-first).
    final entry = find
        .ancestor(of: openLabel, matching: find.byType(Semantics))
        .first;
    // Positive control: the chevron sits inside the checked subtree.
    expect(
      find.descendant(
        of: entry,
        matching: find.byIcon(ZSymbols.chevron_right),
      ),
      findsOneWidget,
    );
    // Ancestor checks alone miss an icon-only button dropped INSIDE the row
    // (check round 1): the whole entry subtree stays button-free...
    expect(
      find.descendant(of: entry, matching: find.byType(IconButton)),
      findsNothing,
    );
    expect(
      find.descendant(
        of: entry,
        matching: find.byWidgetPredicate(
          (widget) => widget is ButtonStyleButton,
        ),
      ),
      findsNothing,
    );
    // ...and no button wraps it either.
    expect(
      find.ancestor(
        of: openLabel,
        matching: find.byWidgetPredicate(
          (widget) => widget is ButtonStyleButton,
        ),
      ),
      findsNothing,
    );
    expect(
      find.ancestor(
        of: openLabel,
        matching: find.byType(IconButton),
      ),
      findsNothing,
    );
    // The whole line is one semantics node carrying the spoken label.
    final node = tester.getSemantics(
      find.text(zh('chat.workflowRun.openSuccessor')),
    );
    expect(node.getSemanticsData().label, zh('chat.workflowRun.openSuccessor'));
    expect(
      node.getSemanticsData().hasAction(SemanticsAction.tap),
      isTrue,
    );
    await tester.tap(find.text(zh('chat.workflowRun.openSuccessor')));
    await tester.pumpAndSettle();

    final page = tester.widget<WorkflowRunPage>(
      find.byType(WorkflowRunPage),
    );
    expect(page.runId, 'dwfrun-successor-4');
    // Resolved by _openRun from the launch metadata, not the old title.
    expect(page.title, '后继运行四号');
  });

  testWidgets('§6-9: an unmirrored successor resolves its name through the '
      'pre-read toolCallId', (tester) async {
    useTallSurface(tester);
    final original = workflowRunFixture(status: 'stopped')
      ..['supersededBy'] = 'dwfrun-successor-5';
    // The pre-read list carries the toolCallId; the launch tool row joined
    // by it carries the name. No mirror entry and no turnHeader metadata —
    // the pre-read toolCallId is the only bridge.
    final launchToolRow = {
      'rowId': 1,
      'kind': 'toolCall',
      'toolName': 'CreateWorkflow',
      'toolCallId': 'call-successor-5',
      'input': {'name': '后继运行五号'},
    };
    final state = ConversationState()
      ..rows = [launchToolRow]
      ..workflowRuns = WorkflowRuns(runs: [original]);
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    conversation.workflowRunsResults.add([
      {
        'runId': 'dwfrun-successor-5',
        'status': 'completed',
        'toolCallId': 'call-successor-5',
      },
    ]);

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: state,
          runId: runIdOf(original),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh('chat.workflowRun.openSuccessor')));
    await tester.pumpAndSettle();

    final page = tester.widget<WorkflowRunPage>(
      find.byType(WorkflowRunPage),
    );
    expect(page.runId, 'dwfrun-successor-5');
    expect(page.title, '后继运行五号');
    expect(page.initialRun, isNotNull);
    expect(page.initialRun!['toolCallId'], 'call-successor-5');
  });

  testWidgets('§6-10: a run without supersededBy has no successor entry', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    await tester.pumpWidget(
      wrap(WorkflowRunPage(state: stateWith(runs: [run]), runId: runIdOf(run))),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh('chat.workflowRun.openSuccessor')), findsNothing);
  });

  testWidgets('§6-11: a port-less page still shows and opens the successor '
      'entry; an unmirrored target skips the list read', (tester) async {
    useTallSurface(tester);
    final original = workflowRunFixture(status: 'stopped')
      ..['supersededBy'] = 'dwfrun-successor-6';
    final successor = workflowRunFixture(status: 'running')
      ..['runId'] = 'dwfrun-successor-6';
    // Mirrored target: plain navigation, no port needed.
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [original, successor]),
          runId: runIdOf(original),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh('chat.workflowRun.openSuccessor')), findsOneWidget);
    await tester.tap(find.text(zh('chat.workflowRun.openSuccessor')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<WorkflowRunPage>(find.byType(WorkflowRunPage)).runId,
      'dwfrun-successor-6',
    );

    // Unmirrored target on a port-less page: replace anyway, empty state.
    // (The replaced route outlives the widget tree swap; reset the navigator
    // first so the second page gets a fresh stack.)
    await tester.pumpWidget(const SizedBox.shrink());
    final state2 = stateWith(runs: [original]);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: state2,
          runId: runIdOf(original),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh('chat.workflowRun.openSuccessor')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<WorkflowRunPage>(find.byType(WorkflowRunPage)).runId,
      'dwfrun-successor-6',
    );
    expect(
      find.text(zh('chat.workflowDetail.notInSession')),
      findsOneWidget,
    );
  });

  testWidgets('§6-11b: a page without a session skips the list read even '
      'with a conversation object', (tester) async {
    useTallSurface(tester);
    final original = workflowRunFixture(status: 'stopped')
      ..['supersededBy'] = 'dwfrun-successor-7';
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    conversation.workflowRunsResults.add([workflowRunFixture()]);
    final state = stateWith(runs: [original]);

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: state,
          runId: runIdOf(original),
          conversation: conversation,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh('chat.workflowRun.openSuccessor')));
    await tester.pumpAndSettle();

    expect(
      tester.widget<WorkflowRunPage>(find.byType(WorkflowRunPage)).runId,
      'dwfrun-successor-7',
    );
    expect(
      recording.calls.where((c) => c.$1 == 'conversationWorkflowRunsV4'),
      isEmpty,
      reason: 'no sessionId means no pre-read (same gate as the fallback reads)',
    );
  });

  testWidgets('an unchanged draft disables Save and sends nothing', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => ['provider/model-a'],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    final save = find.text(zh('common.save'));
    final button = tester.widget<ButtonStyleButton>(
      find.ancestor(of: save, matching: find.bySubtype<ButtonStyleButton>()),
    );
    expect(button.onPressed, isNull, reason: 'no diff, Save stays disabled');
    // The consequence line is hidden while nothing changed.
    expect(find.text(zh('chat.workflowRun.consequence.running')), findsNothing);
    await tester.tap(save, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(
      recording.calls.where((c) => c.$1 == 'amendWorkflowRunSettings'),
      isEmpty,
    );
  });

  testWidgets('the initial concurrency prefers concurrencyCeiling when cap is '
      'throttled', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    // The effective cap is throttled down; the intent (limit) is absent,
    // so the ceiling is the official initial — never the cap.
    run['concurrency'] = {'cap': 2, 'ceiling': 9};
    run['concurrencyCeiling'] = 9;
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => ['provider/model-a'],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    final limitField = find.byType(TextField).first;
    expect(tester.widget<TextField>(limitField).controller!.text, '9');

    // Changing only the model must not drag the concurrency along.
    await pickModel(tester, 'provider/model-a');
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();

    final amend = recording.calls
        .where((c) => c.$1 == 'amendWorkflowRunSettings')
        .single;
    expect(amend.$2, ['s1', runIdOf(run), 'provider/model-a', null, false]);
  });

  testWidgets('the consequence line follows the run status', (tester) async {
    useTallSurface(tester);
    for (final entry in {
      'pending': zh('chat.workflowRun.consequence.pending'),
      'stopped': zh('chat.workflowRun.consequence.stopped'),
      'errored': zh('chat.workflowRun.consequence.errored'),
    }.entries) {
      final run = workflowRunFixture(status: entry.key);
      final recording = RecordingCalls();
      final conversation = FakeConversation(recording);
      await tester.pumpWidget(
        wrap(
          WorkflowRunPage(
            state: stateWith(runs: [run]),
            runId: runIdOf(run),
            conversation: conversation,
            sessionId: 's1',
            loadAvailableModels: () async => ['provider/model-a'],
          ),
        ),
      );

      await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
      await tester.pumpAndSettle();
      final limitField = find.byType(TextField).first;
      await tester.enterText(limitField, '6');
      await tester.pump();
      expect(find.text(entry.value), findsOneWidget, reason: entry.key);
      // Pending / stopped / errored all restart: brand tone + replay.
      final context = tester.element(find.byType(Scaffold).last);
      final text = tester.widget<Text>(find.text(entry.value));
      expect(text.style?.color, ZInk.accentText(context), reason: entry.key);
      expect(
        find.descendant(
          of: find.ancestor(
            of: find.text(entry.value),
            matching: find.byType(Container),
          ),
          matching: find.byIcon(ZSymbols.replay),
        ),
        findsOneWidget,
        reason: entry.key,
      );
      final strip = tester.widget<Container>(
        find
            .ancestor(
              of: find.text(entry.value),
              matching: find.byType(Container),
            )
            .first,
      );
      expect(
        (strip.decoration! as BoxDecoration).color,
        ZInk.accent(context).withValues(alpha: 0.10),
        reason: entry.key,
      );
      // Close the sheet before the next iteration.
      await tester.tapAt(const Offset(2, 2));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('a settings start_failed rejection carries the ack message', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    conversation.amendWorkflowRunSettingsResults.add(const {
      'status': 'rejected',
      'reasonCode': 'fault.command.workflowRunSettingsRejected.start_failed',
      'message': 'port unavailable',
    });
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => ['provider/model-a'],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    final limitField = find.byType(TextField).first;
    await tester.enterText(limitField, '4');
    await tester.pump();
    await tester.tap(find.text(zh('common.save')));
    await tester.pumpAndSettle();

    expect(
      find.text(zh('chat.workflowRun.rejection.settings.start_failed', [
        'port unavailable',
      ])),
      findsOneWidget,
    );
  });

  // ---------------------------------------------- rework: visual alignment

  testWidgets('the AppBar actions follow the run state (visual §3.4.1)', (
    tester,
  ) async {
    useTallSurface(tester);
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);

    // Running: configure + stop, in that order.
    final running = workflowRunFixture();
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [running]),
          runId: runIdOf(running),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );
    expect(appBarIconButtons(), findsNWidgets(2));
    expect(find.byTooltip(zh('chat.workflowRun.settings')), findsOneWidget);
    expect(find.byTooltip(zh('chat.workflowRun.cancel')), findsOneWidget);
    expect(find.byTooltip(zh('chat.workflowRun.resume')), findsNothing);
    // The stop glyph alone carries the danger tone.
    final stopIcon = tester.widget<Icon>(
      find.descendant(
        of: find.byTooltip(zh('chat.workflowRun.cancel')),
        matching: find.byType(Icon),
      ),
    );
    expect(
      stopIcon.color,
      ZInk.dangerTone(tester.element(find.byType(Scaffold))),
    );
    // Fixed left-to-right order: configure sits left of stop.
    expect(
      appBarActionDx(tester, zh('chat.workflowRun.settings')),
      lessThan(appBarActionDx(tester, zh('chat.workflowRun.cancel'))),
    );

    // Stopped and resumable: configure + resume, the stop icon gone.
    final stopped = workflowRunFixture(status: 'stopped', stopReason: 'user')
      ..['resumable'] = true;
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [stopped]),
          runId: runIdOf(stopped),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );
    expect(appBarIconButtons(), findsNWidgets(2));
    expect(find.byTooltip(zh('chat.workflowRun.settings')), findsOneWidget);
    expect(find.byTooltip(zh('chat.workflowRun.resume')), findsOneWidget);
    expect(find.byTooltip(zh('chat.workflowRun.cancel')), findsNothing);
    // Configure still sits left of resume.
    expect(
      appBarActionDx(tester, zh('chat.workflowRun.settings')),
      lessThan(appBarActionDx(tester, zh('chat.workflowRun.resume'))),
    );

    // Completed: no action at all (the AppBar keeps only the back button).
    final completed = workflowRunFixture(status: 'completed');
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [completed]),
          runId: runIdOf(completed),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );
    expect(appBarIconButtons(), findsNothing);
  });

  testWidgets('the consequence strip icon and tone follow the key '
      '(visual §3.4.2)', (tester) async {
    useTallSurface(tester);

    // Running + only a concurrency change: brand tone + check.
    final running = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [running]),
          runId: runIdOf(running),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => ['provider/model-a'],
        ),
      ),
    );
    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '5');
    await tester.pump();

    final context = tester.element(find.byType(Scaffold).last);
    final liveKey = zh('chat.workflowRun.consequence.concurrencyLive');
    final liveText = tester.widget<Text>(find.text(liveKey));
    expect(liveText.style?.color, ZInk.accentText(context));
    final liveStrip = tester.widget<Container>(
      find
          .ancestor(
            of: find.text(liveKey),
            matching: find.byType(Container),
          )
          .first,
    );
    final liveFill = (liveStrip.decoration! as BoxDecoration).color!;
    expect(liveFill, ZInk.accent(context).withValues(alpha: 0.10));
    expect(liveFill.a, 0.10);
    expect(
      find.descendant(
        of: find.ancestor(
          of: find.text(liveKey),
          matching: find.byType(Container),
        ),
        matching: find.byIcon(ZSymbols.check),
      ),
      findsOneWidget,
    );

    // Running + a model change: the warning tone + replay.
    await pickModel(tester, 'provider/model-a');
    final runningKey = zh('chat.workflowRun.consequence.running');
    final restartText = tester.widget<Text>(find.text(runningKey));
    expect(restartText.style?.color, ZInk.warningTone(context));
    final restartStrip = tester.widget<Container>(
      find
          .ancestor(
            of: find.text(runningKey),
            matching: find.byType(Container),
          )
          .first,
    );
    final restartFill = (restartStrip.decoration! as BoxDecoration).color!;
    expect(restartFill, ZInk.warningTone(context).withValues(alpha: 0.10));
    expect(restartFill.a, 0.10);
    expect(
      find.descendant(
        of: find.ancestor(
          of: find.text(runningKey),
          matching: find.byType(Container),
        ),
        matching: find.byIcon(ZSymbols.replay),
      ),
      findsOneWidget,
    );
  });

  testWidgets('a catalog entry with an empty model segment keeps its raw '
      'value (visual §3.4.3)', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => ['p/', 'provider/model-a'],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ModelOptionField));
    await tester.pumpAndSettle();
    // `p/` carries a provider but no model half: the row must fall back to
    // the raw value instead of rendering a blank main line.
    expect(
      find.descendant(
        of: find.byType(ListView),
        matching: find.text('p/'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('an untouched settings draft shows no consequence strip', (
    tester,
  ) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => ['provider/model-a'],
        ),
      ),
    );

    await tester.tap(find.byTooltip(zh('chat.workflowRun.settings')));
    await tester.pumpAndSettle();
    for (final key in const [
      'chat.workflowRun.consequence.concurrencyLive',
      'chat.workflowRun.consequence.pending',
      'chat.workflowRun.consequence.running',
      'chat.workflowRun.consequence.stopped',
      'chat.workflowRun.consequence.errored',
    ]) {
      expect(find.text(zh(key)), findsNothing, reason: key);
    }
  });

  testWidgets('the settings sheet fits a 360dp phone in both locales '
      '(visual §3.4.2)', (tester) async {
    usePhoneSurface(tester);
    for (final locale in const ['zh-CN', 'en-US']) {
      // Drop the previous pass's modal sheets with the whole tree: pumping a
      // new MaterialApp alone keeps the old Navigator state and its routes.
      await tester.pumpWidget(const SizedBox.shrink());
      final run = workflowRunFixture();
      final recording = RecordingCalls();
      final conversation = FakeConversation(recording);
      await tester.pumpWidget(
        wrap(
          WorkflowRunPage(
            state: stateWith(runs: [run]),
            runId: runIdOf(run),
            conversation: conversation,
            sessionId: 's1',
            loadAvailableModels: () async => [
              'provider/model-a',
              'magpie/auto/deepseek-v4.1-flash',
            ],
          ),
          locale: locale,
        ),
      );
      expect(
        tester.takeException(),
        isNull,
        reason: '$locale: the run page renders without overflow',
      );

      await tester.tap(
        find.byTooltip(
          trByKeyP(locale, 'chat.workflowRun.settings', const []),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.takeException(),
        isNull,
        reason: '$locale: the settings sheet opens without overflow',
      );

      // Both steppers keep the 48dp touch target at the narrowest width.
      for (final key in const [
        'chat.workflowRun.concurrencyDown',
        'chat.workflowRun.concurrencyUp',
      ]) {
        final stepper = find.ancestor(
          of: find.byTooltip(trByKeyP(locale, key, const [])),
          matching: find.byType(IconButton),
        );
        expect(
          tester.getSize(stepper),
          const Size(48, 48),
          reason: '$locale: $key keeps the 48dp touch target',
        );
      }

      await tester.enterText(find.byType(TextField).first, '5');
      await tester.pump();
      expect(
        find.text(
          trByKeyP(
            locale,
            'chat.workflowRun.consequence.concurrencyLive',
            const [],
          ),
        ),
        findsOneWidget,
        reason: '$locale: the concurrency draft shows its consequence',
      );
      expect(
        tester.takeException(),
        isNull,
        reason: '$locale: the concurrency editor lays out without overflow',
      );

      await tester.tap(find.byType(ModelOptionField));
      await tester.pumpAndSettle();
      expect(
        find.text('auto/deepseek-v4.1-flash'),
        findsOneWidget,
        reason: '$locale: the third-party model row is listed',
      );
      expect(
        find.text('magpie'),
        findsOneWidget,
        reason: '$locale: the third-party provider subtitle is listed',
      );
      expect(
        tester.takeException(),
        isNull,
        reason: '$locale: the model list sheet opens without overflow',
      );
    }
  });

  testWidgets('en-US locks the rework copy', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
          loadAvailableModels: () async => ['provider/model-a'],
        ),
        locale: 'en-US',
      ),
    );

    await tester.tap(find.byTooltip('Configure workflow'));
    await tester.pumpAndSettle();
    final limitField = find.byType(TextField).first;
    await tester.enterText(limitField, '7');
    await tester.pump();
    expect(
      find.text('Applies to this run right away; no new run is started.'),
      findsOneWidget,
    );
  });

  testWidgets('en-US locks a rejection copy', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording);
    conversation.cancelBackgroundWorkResults.add(const {
      'status': 'rejected',
      'reasonCode': 'fault.command.backgroundWorkCancelRejected.not_running',
    });
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
        ),
        locale: 'en-US',
      ),
    );

    await tester.tap(find.byTooltip('Stop run'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Stop run'));
    await tester.pumpAndSettle();

    expect(
      find.text('This run has already ended, so nothing was stopped.'),
      findsOneWidget,
    );
  });

  // ----------------------------------------- header concurrency (12-04 R1-R4)

  testWidgets('AC1: a throttled running run shows 最大并发数 4 in the chip '
      'row and no concurrency item in the info line', (tester) async {
    useTallSurface(tester);
    final base = workflowRunFixture();
    base['concurrency'] = {'cap': 4, 'ceiling': 14, 'limit': 12};
    base['concurrencyCeiling'] = 14;

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [base]),
          runId: runIdOf(base),
          workStartedAt: 60000,
          workEndedAt: 125000,
        ),
      ),
    );

    // The chip row keeps 运行中 and appends the warning-tone label.
    final statusText = find.descendant(
      of: find.byType(WorkflowRunPage),
      matching: find.text(zh('chat.workflowCard.status.running')),
    );
    expect(statusText, findsOneWidget);
    final chipRowFinder = find.ancestor(
      of: statusText,
      matching: find.byType(Wrap),
    );
    expect(chipRowFinder, findsOneWidget, reason: 'one header chip row');
    final chipRow = tester.widget<Wrap>(chipRowFinder);
    final labelText = find.text(zh('chat.workflowRun.concurrencyLabel', ['4']));
    expect(labelText, findsOneWidget);
    expect(
      tester
          .widget<Text>(
            find.descendant(
              of: find.byWidget(chipRow.children.last),
              matching: find.byType(Text),
            ),
          )
          .data,
      zh('chat.workflowRun.concurrencyLabel', ['4']),
      reason: 'R2: the concurrency chip is appended last in the chip row',
    );
    // R1: the info line is exactly 用时 · tokens — no third concurrency item.
    final context = tester.element(find.byType(WorkflowRunPage));
    expect(
      tester.widget<Text>(labelText).style?.color,
      ZInk.warningTone(context),
      reason: 'R2: the chip keeps the warning tone',
    );
    final expectedMeta = '${zh('chat.turn.worked', [
      zh('chat.time.minSec', ['1', '5']),
    ])} · ${zh('chat.workflowCard.tokens', [
      compactTokens(context, 38994588),
    ])}';
    expect(find.text(expectedMeta), findsOneWidget);
  });

  testWidgets('AC2: a run at the default cap shows no concurrency label or '
      'info item', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    run['concurrency'] = {'cap': 14, 'ceiling': 14};

    await tester.pumpWidget(
      wrap(WorkflowRunPage(state: stateWith(runs: [run]), runId: runIdOf(run))),
    );

    expect(find.text(zh('chat.workflowCard.status.running')), findsOneWidget);
    expect(
      find.textContaining(zhConcurrencyLabelPrefix()),
      findsNothing,
    );
    expect(
      find.textContaining(zh('chat.workflowDetail.health.concurrency', [''])),
      findsNothing,
    );
  });

  testWidgets('AC2b: without a configured bound a throttled cap still shows '
      'the label, and a cap above the default ceiling stays hidden',
      (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    final state = stateWith(runs: [run]);
    await tester.pumpWidget(
      wrap(WorkflowRunPage(state: state, runId: runIdOf(run))),
    );

    // No `limit` is the common throttled form on the wire: the bound falls
    // back to the ceiling and the effective cap is what the user must see.
    run['concurrency'] = {'cap': 4, 'ceiling': 14};
    state.workflowRuns = WorkflowRuns(runs: [run]);
    state.notifyListeners();
    await tester.pump();
    expect(
      find.text(zh('chat.workflowRun.concurrencyLabel', ['4'])),
      findsOneWidget,
    );

    // Back at or above the default ceiling: shown == bound == ceiling → hidden.
    run['concurrency'] = {'cap': 20, 'ceiling': 14};
    state.workflowRuns = WorkflowRuns(runs: [run]);
    state.notifyListeners();
    await tester.pump();
    expect(find.textContaining(zhConcurrencyLabelPrefix()), findsNothing);

    // `limit` equal to the ceiling is still a configured bound: a lower cap
    // shows the cap instead of treating the bound as the default.
    final limitAtCeiling = workflowRunFixture()
      ..['concurrency'] = {'cap': 4, 'ceiling': 14, 'limit': 14};
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [limitAtCeiling]),
          runId: runIdOf(limitAtCeiling),
        ),
      ),
    );
    expect(
      find.text(zh('chat.workflowRun.concurrencyLabel', ['4'])),
      findsOneWidget,
    );
  });

  testWidgets('AC3: a configured non-default bound shows 最大并发数 6 even at '
      'the same effective cap, with no cooldown suffix', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    run['concurrency'] = {'cap': 6, 'ceiling': 14, 'limit': 6};

    await tester.pumpWidget(
      wrap(WorkflowRunPage(state: stateWith(runs: [run]), runId: runIdOf(run))),
    );

    expect(
      find.text(zh('chat.workflowRun.concurrencyLabel', ['6'])),
      findsOneWidget,
    );
    expect(
      find.textContaining(zhConcurrencyCooldownPrefix()),
      findsNothing,
    );
    final pageState = tester.state<State<WorkflowRunPage>>(
      find.byType(WorkflowRunPage),
    );
    expect(
      (pageState as dynamic).cooldownTickerArmed,
      isFalse,
      reason: 'no cooldown hint → no periodic timer (R3)',
    );
  });

  testWidgets('AC4: lowering the saved bound below the effective cap shows '
      'the bound (最大并发数 1)', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    run['concurrency'] = {'cap': 4, 'ceiling': 14, 'limit': 1};

    await tester.pumpWidget(
      wrap(WorkflowRunPage(state: stateWith(runs: [run]), runId: runIdOf(run))),
    );

    expect(
      find.text(zh('chat.workflowRun.concurrencyLabel', ['1'])),
      findsOneWidget,
    );
    expect(
      find.text(zh('chat.workflowRun.concurrencyLabel', ['4'])),
      findsNothing,
    );
  });

  testWidgets('AC5: terminal and replaced states hide the label; live and '
      'user-stopped states show it', (tester) async {
    useTallSurface(tester);

    // `completed` is a real terminal status; `paused` is an unknown status
    // kept to guard the default-hidden branch (settings only for live states).
    for (final status in ['completed', 'paused']) {
      final run = workflowRunFixture(status: status);
      run['concurrency'] = {'cap': 4, 'ceiling': 14, 'limit': 12};
      await tester.pumpWidget(
        wrap(
          WorkflowRunPage(state: stateWith(runs: [run]), runId: runIdOf(run)),
        ),
      );
      expect(
        find.text(zh('chat.workflowRun.concurrencyLabel', ['4'])),
        findsNothing,
        reason: '$status: settings are no longer amendable',
      );
    }

    // `errored` and `pending` are still amendable live states.
    for (final status in ['errored', 'pending']) {
      final run = workflowRunFixture(status: status);
      run['concurrency'] = {'cap': 4, 'ceiling': 14, 'limit': 12};
      await tester.pumpWidget(
        wrap(
          WorkflowRunPage(state: stateWith(runs: [run]), runId: runIdOf(run)),
        ),
      );
      expect(
        find.text(zh('chat.workflowRun.concurrencyLabel', ['4'])),
        findsOneWidget,
        reason: '$status: settings remain amendable',
      );
    }

    // A stopped run whose stopReason is `superseded` counts as replaced even
    // without the supersededBy pointer (R2: not amendable).
    final stoppedBySupersede =
        workflowRunFixture(status: 'stopped', stopReason: 'superseded')
          ..['concurrency'] = {'cap': 4, 'ceiling': 14, 'limit': 12};
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [stoppedBySupersede]),
          runId: runIdOf(stoppedBySupersede),
        ),
      ),
    );
    expect(
      find.text(zh('chat.workflowRun.concurrencyLabel', ['4'])),
      findsNothing,
    );

    // Isolates the `supersededBy` signal: the current desktop only emits the
    // pointer when the stop reason is `superseded`, so this combination is not
    // a wire form; R2 still lists the pointer as an independent hide signal.
    final stoppedWithSuccessor =
        workflowRunFixture(status: 'stopped', stopReason: 'user')
          ..['concurrency'] = {'cap': 4, 'ceiling': 14, 'limit': 12}
          ..['supersededBy'] = 'dwfrun-next';
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [stoppedWithSuccessor]),
          runId: runIdOf(stoppedWithSuccessor),
        ),
      ),
    );
    expect(
      find.text(zh('chat.workflowRun.concurrencyLabel', ['4'])),
      findsNothing,
    );

    final stopped = workflowRunFixture(status: 'stopped', stopReason: 'user');
    stopped['concurrency'] = {'cap': 4, 'ceiling': 14, 'limit': 12};
    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [stopped]),
          runId: runIdOf(stopped),
        ),
      ),
    );
    expect(
      find.text(zh('chat.workflowRun.concurrencyLabel', ['4'])),
      findsOneWidget,
    );
  });

  testWidgets('AC6: a capability-probed unsupported amend keeps the concurrency '
      'label but hides the settings button', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    run['concurrency'] = {'cap': 4, 'ceiling': 14, 'limit': 12};
    final recording = RecordingCalls();
    final conversation = FakeConversation(recording)
      ..workflowAmendSettingsSupported = false;

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          conversation: conversation,
          sessionId: 's1',
        ),
      ),
    );

    // R2 reads the run status alone; the capability gate only governs the
    // settings entry (regression: the button stays hidden).
    expect(
      find.text(zh('chat.workflowRun.concurrencyLabel', ['4'])),
      findsOneWidget,
    );
    expect(find.byTooltip(zh('chat.workflowRun.settings')), findsNothing);
  });

  testWidgets('AC7: a 60s cooldown renders the end time, drops it after the '
      'estimate passes and keeps the label ticking on the injected clock',
      (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    run['concurrency'] = {
      'cap': 4,
      'ceiling': 14,
      'limit': 12,
      'cooldownMs': 60000,
    };
    const nowMs = 1793700000000;
    var now = DateTime.fromMillisecondsSinceEpoch(nowMs);

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          clock: () => now,
        ),
      ),
    );

    // The estimate is first sighting (now) + 60s; hh:mm, 24-hour zero-pad.
    final end = DateTime.fromMillisecondsSinceEpoch(nowMs + 60000).toLocal();
    final label = '${end.hour.toString().padLeft(2, '0')}:'
        '${end.minute.toString().padLeft(2, '0')}';
    expect(
      find.text('${zh('chat.workflowRun.concurrencyLabel', ['4'])} · '
          '${zh('chat.workflowRun.concurrencyCooldown', [label])}'),
      findsOneWidget,
    );

    // Past the estimate the cooldown suffix disappears; the label stays and
    // the ticker is disarmed (no pending-timer complaint at teardown).
    now = DateTime.fromMillisecondsSinceEpoch(nowMs + 61000);
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.text(zh('chat.workflowRun.concurrencyLabel', ['4'])),
      findsOneWidget,
    );
    expect(
      find.textContaining(zhConcurrencyCooldownPrefix()),
      findsNothing,
    );
    final pageState = tester.state<State<WorkflowRunPage>>(
      find.byType(WorkflowRunPage),
    );
    expect(
      (pageState as dynamic).cooldownTickerArmed,
      isFalse,
      reason: 'the cooldown estimate passed — the 1s ticker must be canceled',
    );
  });

  testWidgets('AC7b: a cooldown ending exactly now hides at once while the '
      'label stays and the ticker disarms', (tester) async {
    useTallSurface(tester);
    final run = workflowRunFixture();
    run['concurrency'] = {
      'cap': 4,
      'ceiling': 14,
      'limit': 12,
      'cooldownMs': 60000,
    };
    const nowMs = 1793700000000;
    var now = DateTime.fromMillisecondsSinceEpoch(nowMs);

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(runs: [run]),
          runId: runIdOf(run),
          clock: () => now,
        ),
      ),
    );
    expect(
      find.textContaining(zhConcurrencyCooldownPrefix()),
      findsOneWidget,
      reason: 'precondition: the cooldown starts out visible',
    );

    now = DateTime.fromMillisecondsSinceEpoch(nowMs + 60000);
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.textContaining(zhConcurrencyCooldownPrefix()),
      findsNothing,
      reason: 'end == now must not count as still cooling (strictly after)',
    );
    expect(
      find.text(zh('chat.workflowRun.concurrencyLabel', ['4'])),
      findsOneWidget,
    );
    expect(coolingTickerArmed(tester), isFalse);
  });

  testWidgets('AC8: unrelated run updates keep the first-seen cooldown stamp; '
      'a replacement concurrency object restarts the estimate', (tester) async {
    useTallSurface(tester);
    final concurrencyA = <String, dynamic>{
      'cap': 4,
      'ceiling': 14,
      'limit': 12,
      'cooldownMs': 120000,
    };
    final run = workflowRunFixture()..['concurrency'] = concurrencyA;
    const nowMs = 1793700000000;
    var now = DateTime.fromMillisecondsSinceEpoch(nowMs);
    final state = stateWith(runs: [run]);

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: state,
          runId: runIdOf(run),
          clock: () => now,
        ),
      ),
    );
    String expectedEnd(int stampMs) {
      final end = DateTime.fromMillisecondsSinceEpoch(stampMs + 120000)
          .toLocal();
      return '${end.hour.toString().padLeft(2, '0')}:'
          '${end.minute.toString().padLeft(2, '0')}';
    }

    final firstEnd = expectedEnd(nowMs);
    expect(
      find.textContaining(
        zh('chat.workflowRun.concurrencyCooldown', [firstEnd]),
      ),
      findsOneWidget,
    );

    // Move the clock first: a re-estimating implementation would compute a
    // different end here, while a first-seen implementation keeps the original.
    now = DateTime.fromMillisecondsSinceEpoch(nowMs + 60000);

    // The real mirror reducer: a patch without `concurrency` shallow-merges
    // (the member instance survives), so the estimate (first sighting +
    // duration) must not move.
    final merged = applyWorkflowRunDelta(state.workflowRuns, {
      'op': 'workflowRun.updated',
      'runId': '${run['runId']}',
      'revision': 43,
      'run': {'lastEventSequence': 43},
    });
    expect(
      identical(merged.runs.single['concurrency'], concurrencyA),
      isTrue,
      reason: 'a patch without concurrency keeps the map instance',
    );
    state.workflowRuns = merged;
    state.notifyListeners();
    await tester.pump();
    expect(
      find.textContaining(
        zh('chat.workflowRun.concurrencyCooldown', [firstEnd]),
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        zh('chat.workflowRun.concurrencyCooldown', [
          expectedEnd(nowMs + 180000),
        ]),
      ),
      findsNothing,
      reason:
          'the patch did not replace concurrency; the estimate must not move',
    );

    // A fresh concurrency object (deserialized patch) is first seen at the
    // later instant: the cooldown estimate moves on (the clock is already at
    // that instant).
    final replaced = <String, dynamic>{
      ...merged.runs.single,
      'concurrency': <String, dynamic>{
        'cap': 4,
        'ceiling': 14,
        'limit': 12,
        'cooldownMs': 120000,
      },
    };
    state.workflowRuns = WorkflowRuns(runs: [replaced]);
    state.notifyListeners();
    await tester.pump();
    final refreshedEnd = expectedEnd(nowMs + 60000);
    expect(
      find.textContaining(
        zh('chat.workflowRun.concurrencyCooldown', [refreshedEnd]),
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        zh('chat.workflowRun.concurrencyCooldown', [firstEnd]),
      ),
      findsNothing,
      reason: 'the replacement object restarted the cooldown estimate',
    );
  });

  testWidgets('AC8b: a run completing during the cooldown hides the label and '
      'disarms the ticker', (tester) async {
    final state = await pumpCoolingRun(tester);
    final run = state.workflowRuns.runs.single;

    state.workflowRuns = WorkflowRuns(runs: [
      Map<String, dynamic>.from(run)..['status'] = 'completed',
    ]);
    state.notifyListeners();
    await tester.pump();

    expect(find.textContaining(zhConcurrencyLabelPrefix()), findsNothing);
    expect(coolingTickerArmed(tester), isFalse);
  });

  testWidgets('AC8c: clearing concurrency during the cooldown disarms the '
      'ticker', (tester) async {
    final state = await pumpCoolingRun(tester);
    final run = state.workflowRuns.runs.single;

    state.workflowRuns = applyWorkflowRunDelta(state.workflowRuns, {
      'op': 'workflowRun.updated',
      'runId': runIdOf(run),
      'revision': 44,
      'cleared': ['concurrency'],
    });
    state.notifyListeners();
    await tester.pump();

    expect(find.textContaining(zhConcurrencyLabelPrefix()), findsNothing);
    expect(coolingTickerArmed(tester), isFalse);
  });

  testWidgets('AC8d: a replacement object without cap during the cooldown '
      'disarms the ticker', (tester) async {
    final state = await pumpCoolingRun(tester);
    final run = state.workflowRuns.runs.single;

    state.workflowRuns = WorkflowRuns(runs: [
      Map<String, dynamic>.from(run)
        ..['concurrency'] = {
          'ceiling': 14,
          'limit': 12,
          'cooldownMs': 60000,
        },
    ]);
    state.notifyListeners();
    await tester.pump();

    expect(find.textContaining(zhConcurrencyLabelPrefix()), findsNothing);
    expect(coolingTickerArmed(tester), isFalse);
  });

  testWidgets('AC8e: a cap back at the default ceiling during the cooldown '
      'disarms the ticker', (tester) async {
    final state = await pumpCoolingRun(tester);
    final run = state.workflowRuns.runs.single;

    state.workflowRuns = WorkflowRuns(runs: [
      Map<String, dynamic>.from(run)
        ..['concurrency'] = {'cap': 14, 'ceiling': 14},
    ]);
    state.notifyListeners();
    await tester.pump();

    expect(find.textContaining(zhConcurrencyLabelPrefix()), findsNothing);
    expect(coolingTickerArmed(tester), isFalse);
  });

  testWidgets('AC8f: a run leaving the mirror with a snapshot disarms the '
      'ticker', (tester) async {
    final state = await pumpCoolingRun(
      tester,
      display: workflowGetRunDisplayFixture(),
    );

    state.workflowRuns = const WorkflowRuns();
    state.notifyListeners();
    await tester.pump();

    expect(
      find.textContaining(zh('chat.workflowDetail.snapshotOnly')),
      findsOneWidget,
    );
    expect(find.textContaining(zhConcurrencyLabelPrefix()), findsNothing);
    expect(coolingTickerArmed(tester), isFalse);
  });

  testWidgets('AC8g: a run leaving the mirror with no snapshot empties the '
      'page and disarms the ticker', (tester) async {
    final state = await pumpCoolingRun(tester);

    state.workflowRuns = const WorkflowRuns();
    state.notifyListeners();
    await tester.pump();

    expect(find.text(zh('chat.workflowDetail.notInSession')), findsOneWidget);
    expect(find.textContaining(zhConcurrencyLabelPrefix()), findsNothing);
    expect(coolingTickerArmed(tester), isFalse);
  });

  testWidgets('AC9: a snapshot-only run renders 并发 4/12 in the health section '
      'and no header concurrency label', (tester) async {
    useTallSurface(tester);
    final base = workflowGetRunDisplayFixture();
    final health = Map<String, dynamic>.from(base['health'] as Map)
      ..['stalledSince'] = 1793703700000
      ..['concurrency'] = {'effective': 4, 'cap': 12}
      ..['consecutiveFailures'] = 2;
    final display = <String, dynamic>{...base, 'health': health};

    await tester.pumpWidget(
      wrap(
        WorkflowRunPage(
          state: stateWith(),
          runId: '${display['runId']}',
          display: display,
        ),
      ),
    );

    final concurrencyText = zh('chat.workflowDetail.health.concurrency', ['4/12']);
    final healthLine = tester.widget<Text>(
      find.textContaining(concurrencyText),
    ).data!;
    expect(
      healthLine,
      contains(zh('chat.workflowDetail.health.stalled', [''])),
      reason: 'anchor: the last-progress item is in the health line',
    );
    expect(
      healthLine.indexOf(concurrencyText),
      greaterThan(
        healthLine.indexOf(zh('chat.workflowDetail.health.stalled', [''])),
      ),
      reason: 'R4: the concurrency item comes after last progress',
    );
    expect(
      healthLine.indexOf(concurrencyText),
      lessThan(
        healthLine.indexOf(zh('chat.workflowDetail.health.failures', ['2'])),
      ),
      reason: 'R4: the concurrency item comes before consecutive failures',
    );
    expect(
      find.textContaining(zhConcurrencyLabelPrefix()),
      findsNothing,
    );
  });

  testWidgets('AC10: en-US renders the finished concurrency label in English',
      (tester) async {
    useTallSurface(tester);
    // Local instants: the single-digit hour locks the hour zero-pad, and the
    // afternoon hour locks 24-hour time in every timezone (CI runs in UTC).
    // Each instant gets a fresh run and concurrency map: first-seen is keyed
    // by the map instance.
    final instants = [
      (DateTime(2026, 11, 4, 3, 0, 0), '03:01'),
      (DateTime(2026, 11, 4, 15, 0, 0), '15:01'),
    ];
    for (final (start, expected) in instants) {
      final run = workflowRunFixture();
      run['concurrency'] = <String, dynamic>{
        'cap': 4,
        'ceiling': 14,
        'limit': 12,
        'cooldownMs': 60000,
      };
      await tester.pumpWidget(
        wrap(
          WorkflowRunPage(
            state: stateWith(runs: [run]),
            runId: runIdOf(run),
            clock: () => start,
          ),
          locale: 'en-US',
        ),
      );
      expect(
        find.text('Max concurrency 4 · cooling down until $expected'),
        findsOneWidget,
        reason: 'local $start',
      );
    }
  });
}

/// [FakeConversation] whose resume command parks on [gate] so the page's
/// local reentrancy guard can be observed while the command is in flight.
class _GatedResumeConversation extends FakeConversation {
  _GatedResumeConversation(super.recording);

  final Completer<void> gate = Completer<void>();

  @override
  Future<Map<String, dynamic>> resumeWorkflowRun(
    String sessionId, {
    required String workId,
    String? name,
  }) async {
    await gate.future;
    return super.resumeWorkflowRun(sessionId, workId: workId, name: name);
  }
}
