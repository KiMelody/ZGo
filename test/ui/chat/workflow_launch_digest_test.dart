// Task 12-04 (workflow successor entry), design §6 cases 13..22: the workflow
// control turn renders a launch digest instead of the worked-duration header
// and the internal model prompt bubble, plus the two grouping rules that keep
// its header a single-row group.
//
// Wire shape (research/successor-entry-evidence.md §3): a control turn is a
// turnHeader carrying `workflowLaunch` (runId/toolCallId/name/amend) followed
// by a `userInput` row whose `origin` is `workflowLaunch` (desktop-to-model
// copy, never rendered).
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/i18n/lexicon.dart';
import 'package:zgo/protocol/conversation_state.dart';
import 'package:zgo/ui/chat/chat_page.dart';
import 'package:zgo/ui/chat/subagent_feed.dart';
import 'package:zgo/ui/chat/timeline.dart';
import 'package:zgo/ui/chat/workflow_card.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';

import '../../helpers/chat_role_fakes.dart';
import '../../protocol/workflow_fixtures.dart';

/// Resolved copy for the default zh-CN locale (the digest reads the lexicon).
String zh(String key, [List<String> args = const []]) =>
    trByKeyP('zh-CN', key, args);

String en(String key, [List<String> args = const []]) =>
    trByKeyP('en-US', key, args);

Widget wrap(Widget child, {String locale = 'zh-CN'}) => MaterialApp(
  theme: buildDarkTheme(),
  darkTheme: buildDarkTheme(),
  builder: (context, inner) => UiSettingsProvider(
    settings: UiSettings()..locale = locale,
    child: inner!,
  ),
  home: Theme(
    data: buildDarkTheme(),
    child: Scaffold(body: child),
  ),
);

/// Whole-page host (the inline Agent expansion lives inside `ChatPage`).
Widget wrapPage(Widget child) => MaterialApp(
  theme: buildDarkTheme(),
  darkTheme: buildDarkTheme(),
  builder: (context, inner) => UiSettingsProvider(
    settings: UiSettings()..locale = 'zh-CN',
    child: inner!,
  ),
  home: child,
);

/// The nearest `Material` ancestor of [finder]: the card's own while the
/// settings band and the card head sit inside one clipped card. Identity
/// comparison is what proves "one card" — a `descendant` check against the
/// band's nearest Material also passes when the band floats OUTSIDE the card
/// and an outer page Material happens to contain both (check round 1).
Material nearestMaterial(WidgetTester tester, Finder finder) => tester
    .widget<Material>(
      find.ancestor(of: finder, matching: find.byType(Material)).first,
    );

/// Rendered line count of the single [text] match (one selection box per
/// line for a plain, single-style paragraph).
int lineCount(WidgetTester tester, String text) => tester
    .renderObject<RenderParagraph>(find.text(text))
    .getBoxesForSelection(TextSelection(baseOffset: 0, extentOffset: text.length))
    .length;

const _promptText =
    'Changed the settings of workflow run dwfrun-original from the GUI: its '
    'subagents are back on the session model.';

/// The control turn's turnHeader for [run], with an optional [amend]; a
/// `amend` carrying `predecessorRunId` marks the run-replacing variant.
Map<String, dynamic> launchHeader({
  required Map<String, dynamic> run,
  Map<String, dynamic>? amend,
  String? name,
  int startedAt = 1793700000000,
}) => {
  'rowId': 41,
  'kind': 'turnHeader',
  'origin': 'workflowLaunch',
  'executionKind': 'controlOnly',
  'state': 'completedSuccess',
  'activeMs': 0,
  'startedAt': startedAt,
  'workflowLaunch': {
    'runId': '${run['runId']}',
    'toolCallId': '${run['toolCallId']}',
    if (name != null) 'name': name,
    if (amend != null) 'amend': amend,
  },
};

/// The internal model prompt row trailing the control turn's header.
Map<String, dynamic> launchPrompt() => {
  'rowId': 42,
  'kind': 'userInput',
  'origin': 'workflowLaunch',
  'text': _promptText,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeConversation conversation;
  late SubagentFeed feed;
  late ChatPreview preview;
  late Future<void> Function(String, Future<dynamic> Function()) onAction;

  setUp(() {
    conversation = FakeConversation(RecordingCalls());
    feed = SubagentFeed(conversation: conversation);
    preview = ChatPreview(FakeWorkspaceContext(RecordingCalls()));
    onAction = (label, action) async => action();
  });

  tearDown(() {
    feed.dispose();
    conversation.dispose();
  });

  Future<void> pumpGroup(
    WidgetTester tester,
    List<Map<String, dynamic>> rows, {
    ConversationState? state,
    bool readOnly = false,
    ChatPageActions? actions,
    String locale = 'zh-CN',
  }) async {
    await tester.pumpWidget(
      wrap(
        ChatTurnGroup(
          key: ValueKey('turn-${rows.first['rowId']}'),
          rows: rows,
          conversation: conversation,
          sessionId: 's1',
          onAction: onAction,
          state: state ?? conversation.state,
          feed: feed,
          preview: preview,
          confirmWindow: const Duration(seconds: 3),
          readOnly: readOnly,
          actions: actions,
        ),
        locale: locale,
      ),
    );
    await tester.pump();
  }

  // -------------------------------------------------------------- grouping

  testWidgets('§6-13: the internal prompt drops; the control header stays a '
      'single-row group', (tester) async {
    final run = workflowRunFixture();
    final rows = [
      launchHeader(run: run),
      launchPrompt(),
      {'rowId': 51, 'kind': 'turnHeader', 'state': 'completedSuccess'},
      {'rowId': 52, 'kind': 'assistantText', 'text': 'next answer'},
    ];
    final groups = groupChatRows(rows);
    expect(groups, hasLength(2));
    expect([for (final r in groups[0]) r['rowId']], [41]);
    expect([for (final r in groups[1]) r['rowId']], [51, 52]);
    // The prompt lands in no group at all.
    expect(
      groups.any((g) => g.any((r) => r['rowId'] == 42)),
      isFalse,
    );
  });

  testWidgets('§6-14: two consecutive control turns keep two groups', (
    tester,
  ) async {
    final runA = workflowRunFixture();
    final runB = workflowRunFixture()..['runId'] = 'dwfrun-second';
    final rows = [
      launchHeader(run: runA),
      launchPrompt(),
      launchHeader(run: runB)..['rowId'] = 43,
      launchPrompt()..['rowId'] = 44,
    ];
    final groups = groupChatRows(rows);
    expect(groups, hasLength(2));
    expect([for (final r in groups[0]) r['rowId']], [41]);
    expect([for (final r in groups[1]) r['rowId']], [43]);
  });

  testWidgets('§6-15: realUser rows and launch-less headers group as before', (
    tester,
  ) async {
    final rows = [
      {
        'rowId': 1,
        'kind': 'userInput',
        'origin': 'realUser',
        'text': 'a question',
      },
      {'rowId': 2, 'kind': 'turnHeader', 'state': 'completedSuccess'},
      {'rowId': 3, 'kind': 'assistantText', 'text': 'an answer'},
      {'rowId': 4, 'kind': 'turnHeader', 'state': 'completedSuccess'},
      {'rowId': 5, 'kind': 'toolCall', 'toolName': 'Read'},
    ];
    final groups = groupChatRows(rows);
    // A header directly after a user group starts a new group; the two
    // adjacent headers merge (the pre-change invariant).
    expect(groups, hasLength(2));
    expect([for (final r in groups[0]) r['rowId']], [1]);
    expect([for (final r in groups[1]) r['rowId']], [2, 3, 4, 5]);
  });

  // -------------------------------------------------------------- rendering

  testWidgets('§6-16: amend with predecessor renders the band-headed digest '
      'card; no turn header, no pill, no bubble, no band tap', (tester) async {
    final successor = workflowRunFixture(status: 'running');
    final amend = <String, dynamic>{
      'predecessorRunId': 'dwfrun-original',
      'subagentModel': {'from': '', 'to': 'provider/model-a'},
      'maxConcurrency': {'from': 2, 'to': 4},
      'ceiling': 8,
    };
    final header = launchHeader(
      run: successor,
      amend: amend,
      name: '十二城市英文短文',
    );
    final state = ConversationState()
      ..rows = [header]
      ..workflowRuns = WorkflowRuns(runs: [successor]);
    final opened = <String>[];
    await pumpGroup(
      tester,
      [header],
      state: state,
      actions: ChatPageActions(
        openWorkflowRun: (context, {
          required runId,
          display,
          title,
          workStartedAt,
          workEndedAt,
        }) {
          opened.add(runId);
        },
      ),
    );

    // One card: the settings band sits above the head inside the same
    // clipped Material.
    expect(find.text(zh('chat.workflowCard.settingsChange.kindLabel')),
        findsOneWidget);
    expect(find.textContaining(en('chat.workflowCard.settingsChange.model',
        ['provider/model-a'])), findsNothing);
    expect(find.text(zh('chat.workflowCard.running')), findsOneWidget);
    expect(find.text('十二城市英文短文'), findsOneWidget);
    expect(find.byType(WorkflowToolCard), findsOneWidget);
    // ...and it IS one card: the band and the run title resolve to the very
    // same nearest Material (identity), and that Material is the clipped,
    // tile-rounded card. A descendant check alone passes with the band
    // floating outside the card whenever an outer Material holds both.
    final bandText = find.text(zh('chat.workflowCard.settingsChange.kindLabel'));
    final bandMaterial = nearestMaterial(tester, bandText);
    expect(
      identical(
        bandMaterial,
        nearestMaterial(tester, find.text(zh('chat.workflowCard.running'))),
      ),
      isTrue,
      reason: 'the band and the card head must share ONE Material',
    );
    expect(bandMaterial.clipBehavior, Clip.antiAlias);
    expect(
      (bandMaterial.shape! as RoundedRectangleBorder).borderRadius,
      BorderRadius.circular(ZRadius.tile),
    );
    // The band spans the card's full width (a card head, not a floating
    // strip): same left and right edges as the card Material.
    final cardRect = tester.getRect(find.byWidget(bandMaterial));
    final bandRect = tester.getRect(
      find.ancestor(of: bandText, matching: find.byType(Container)).first,
    );
    expect(bandRect.left, cardRect.left);
    expect(bandRect.right, cardRect.right);
    expect(bandRect.top, cardRect.top);

    // No worked-duration header line and no terminal pill.
    expect(find.textContaining('已工作'), findsNothing);
    expect(find.text(zh('phase.completedSuccess')), findsNothing);
    // No internal prompt bubble anywhere.
    expect(find.textContaining('Changed the settings'), findsNothing);

    // The chevron opens the run; the band itself is not a tap target.
    await tester.tap(find.byIcon(ZSymbols.chevron_right));
    expect(opened, ['${successor['runId']}']);

    // The band's kind label is not inside a tappable InkWell/InkResponse.
    expect(find.ancestor(of: bandText, matching: find.byType(InkWell)),
        findsNothing);
  });

  testWidgets('§6-17: amend without predecessor renders only the standalone '
      'strip', (tester) async {
    final run = workflowRunFixture();
    final header = launchHeader(
      run: run,
      amend: {
        'subagentModel': {'from': 'provider/model-x', 'to': ''},
        'maxConcurrency': {'from': 1, 'to': 4},
        'ceiling': 8,
      },
    );
    final state = ConversationState()
      ..rows = [header]
      ..workflowRuns = WorkflowRuns(runs: [run]);
    await pumpGroup(
      tester,
      [header],
      state: state,
      actions: ChatPageActions(
        openWorkflowRun: (context, {
          required runId,
          display,
          title,
          workStartedAt,
          workEndedAt,
        }) {},
      ),
    );

    expect(find.byType(WorkflowToolCard), findsNothing);
    expect(find.byIcon(ZSymbols.chevron_right), findsNothing);
    expect(find.text(zh('chat.workflowCard.settingsChange.kindLabel')),
        findsOneWidget);
    expect(
      find.textContaining(
        zh('chat.workflowCard.settingsChange.modelSession'),
      ),
      findsOneWidget,
    );
    // The strip carries the tile radius and the head-height floor.
    final strip = tester.widgetList<Container>(find.byType(Container)).where(
      (c) => c.decoration is BoxDecoration &&
          (c.decoration as BoxDecoration).borderRadius != null &&
          c.constraints?.minHeight == ZTile.headHeight,
    );
    expect(strip, hasLength(1));
    expect(
      ((strip.single.decoration as BoxDecoration).borderRadius as BorderRadius)
          .topLeft
          .x,
      ZRadius.tile,
    );
  });

  testWidgets('§6-18: a panel-launched turn (no amend) renders the card alone',
      (tester) async {
    final run = workflowRunFixture(status: 'running');
    final header = launchHeader(run: run, name: '面板启动');
    final state = ConversationState()
      ..rows = [header]
      ..workflowRuns = WorkflowRuns(runs: [run]);
    await pumpGroup(tester, [header], state: state);

    expect(find.byType(WorkflowToolCard), findsOneWidget);
    expect(find.text(zh('chat.workflowCard.running')), findsOneWidget);
    expect(find.text(zh('chat.workflowCard.settingsChange.kind')), findsNothing);
    expect(find.text(zh('chat.workflowCard.settingsChange.kindLabel')),
        findsNothing);
    expect(find.byIcon(ZSymbols.tune), findsNothing);
  });

  testWidgets('§6-19: a run missing from the mirror says 未找到运行记录 and '
      'keeps the band on the same card', (tester) async {
    final run = workflowRunFixture();
    final header = launchHeader(
      run: run,
      amend: {
        'predecessorRunId': 'dwfrun-original',
        'subagentModel': {'from': '', 'to': 'provider/model-a'},
      },
      name: '未镜像运行',
    );
    // Mirror holds nothing.
    final state = ConversationState()..rows = [header];
    await pumpGroup(tester, [header], state: state);

    expect(find.text(zh('chat.workflowCard.runMissing')), findsOneWidget);
    expect(find.text(zh('chat.workflowCard.unavailable')), findsNothing);
    expect(find.byIcon(ZSymbols.chevron_right), findsNothing);
    expect(find.text(zh('chat.workflowCard.settingsChange.kindLabel')),
        findsOneWidget);
    expect(find.text('未镜像运行'), findsOneWidget);
    // Band + message card still share ONE Material: identity of the nearest
    // Material ancestor of each (see [nearestMaterial]).
    final band = find.text(zh('chat.workflowCard.settingsChange.kindLabel'));
    expect(
      identical(
        nearestMaterial(tester, band),
        nearestMaterial(tester, find.text(zh('chat.workflowCard.runMissing'))),
      ),
      isTrue,
      reason: 'the band and the missing-run card head must share ONE Material',
    );
  });

  testWidgets('§6-20: readOnly hides the drill-in but keeps the card and band',
      (tester) async {
    final successor = workflowRunFixture(status: 'running');
    final header = launchHeader(
      run: successor,
      amend: {
        'predecessorRunId': 'dwfrun-original',
        'subagentModel': {'from': '', 'to': 'provider/model-a'},
      },
    );
    final state = ConversationState()
      ..rows = [header]
      ..workflowRuns = WorkflowRuns(runs: [successor]);
    await pumpGroup(
      tester,
      [header],
      state: state,
      readOnly: true,
      actions: ChatPageActions(
        openWorkflowRun: (context, {
          required runId,
          display,
          title,
          workStartedAt,
          workEndedAt,
        }) {},
      ),
    );

    expect(find.byIcon(ZSymbols.chevron_right), findsNothing);
    expect(find.byType(WorkflowToolCard), findsOneWidget);
    expect(find.text(zh('chat.workflowCard.running')), findsOneWidget);
    expect(find.text(zh('chat.workflowCard.settingsChange.kindLabel')),
        findsOneWidget);
  });

  testWidgets('§6-20b: the read-only inline Agent expansion never shows the '
      'internal prompt', (tester) async {
    // The Agent tool card's inline expansion mounts child rows through
    // ChatRow directly — no ChatTurnGroup — so the grouping rule that drops
    // the prompt in the main chat and the detail page does not run there.
    final gateway = FakeChatGateway();
    final child = ConversationState();
    gateway.childStates['sess_child_1'] = child;
    final successor = workflowRunFixture(status: 'running');
    child.applyFrame({
      'toSeq': 1,
      'payload': {
        'kind': 'snapshot',
        'snapshot': {
          'sessionId': 'sess_child_1',
          'logEpoch': 'ce1',
          'revision': 1,
          'rows': {
            'window': [
              launchHeader(
                run: successor,
                amend: {
                  'predecessorRunId': 'dwfrun-child-old',
                  'subagentModel': {'from': '', 'to': 'provider/model-a'},
                },
              )..['rowId'] = 10,
              launchPrompt()..['rowId'] = 11,
              {'rowId': 12, 'kind': 'assistantText', 'text': '子会话结论：完成'},
            ],
            'totalCount': 3,
            'firstRowId': 10,
          },
        },
      },
    }, onGap: () => fail('unexpected gap'));
    await tester.pumpWidget(
      wrapPage(ChatPage(host: gateway, sessionId: 's1', title: 't')),
    );
    gateway.feedSnapshot([
      {'rowId': 1, 'kind': 'userInput', 'text': '去调研'},
      {
        'rowId': 2,
        'kind': 'toolCall',
        'toolName': 'Agent',
        'toolCallId': 'call_1',
        'status': 'success',
        'inputText':
            '{"description":"调研通知层","prompt":"p","subagent_type":"Explore"}',
      },
      {
        'rowId': 3,
        'kind': 'subagent',
        'parentToolCallId': 'call_1',
        'childSessionId': 'sess_child_1',
        'subagentType': 'Explore',
        'status': 'success',
        'summaryText': '调研通知层',
        'workId': 'agent_1',
      },
    ]);
    await tester.pumpAndSettle();

    // Open the inline expansion.
    await tester.tap(find.textContaining('已启动 · 调研通知层'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Positive control: the child transcript IS mounted, so the next line
    // cannot pass by rendering nothing at all.
    expect(find.textContaining('子会话结论'), findsWidgets);
    expect(
      find.textContaining(_promptText),
      findsNothing,
      reason: 'PRD R3: the internal prompt is never rendered',
    );
  });

  // ------------------------------------------------------------- copy/visual

  testWidgets('§6-21a: the four settings-change copies, zh and en', (
    tester,
  ) async {
    Future<void> pumpWithAmend(Map<String, dynamic> amend) async {
      final run = workflowRunFixture();
      final header = launchHeader(run: run, amend: amend);
      final state = ConversationState()
        ..rows = [header]
        ..workflowRuns = WorkflowRuns(runs: [run]);
      await pumpGroup(tester, [header], state: state);
    }

    final kind = zh('chat.workflowCard.settingsChange.kindLabel');

    // Model to a concrete id (session provider empty → bare id). A single
    // item is the last item: no trailing separator.
    await pumpWithAmend({
      'subagentModel': {'from': '', 'to': 'model-a'},
      'predecessorRunId': 'p0',
    });
    expect(find.text(kind), findsOneWidget);
    expect(
      find.text(zh('chat.workflowCard.settingsChange.model', ['model-a'])),
      findsOneWidget,
    );
    expect(find.text(zh('chat.workflowCard.settingsChange.limitDefault')),
        findsNothing);

    // Session model ("to" empty).
    await pumpWithAmend({
      'subagentModel': {'from': 'model-a', 'to': ''},
      'predecessorRunId': 'p0',
    });
    expect(find.text(kind), findsOneWidget);
    expect(
      find.text(zh('chat.workflowCard.settingsChange.modelSession')),
      findsOneWidget,
    );

    // Concurrency to a number below the ceiling.
    await pumpWithAmend({
      'maxConcurrency': {'from': 1, 'to': 4},
      'ceiling': 8,
      'predecessorRunId': 'p0',
    });
    expect(find.text(kind), findsOneWidget);
    expect(
      find.text(zh('chat.workflowCard.settingsChange.limit', ['4'])),
      findsOneWidget,
    );

    // Concurrency reset to the ceiling (the last item drops the separator).
    await pumpWithAmend({
      'maxConcurrency': {'from': 4, 'to': 8},
      'ceiling': 8,
      'predecessorRunId': 'p0',
    });
    expect(
      find.text(zh('chat.workflowCard.settingsChange.limitDefault')),
      findsOneWidget,
    );
    expect(find.text(zh('chat.workflowCard.settingsChange.kind')), findsNothing);

    // An amend with no change item shows the colon-less kind copy.
    await pumpWithAmend({'predecessorRunId': 'p0'});
    expect(find.text(zh('chat.workflowCard.settingsChange.kind')),
        findsOneWidget);
    expect(find.text(kind), findsNothing);
  });

  test('§6-21e: modelValueLabelOf labels the wire value by its own '
      'provider and drops the thought-level suffix', () {
    // The settings change's `to` as the desktop stores it (device
    // 2026-12-05): a `provider/model$level` composite.
    expect(
      modelValueLabelOf('account:zai-individual-coding-plan/GLM-5.4\$max'),
      'GLM-5.4',
    );
    // A third-party value keeps its own provider; the model half may keep
    // slashes of its own.
    expect(
      modelValueLabelOf('magpie/auto/deepseek-v4.1-flash\$ultra'),
      'magpie/auto/deepseek-v4.1-flash',
    );
    // Slash-less values carry no provider; a `$` at index 0 of the model
    // half is not a level suffix, so both are labelled as-is (a third-party
    // provider is prefixed, which here reproduces the raw value).
    expect(modelValueLabelOf('model-a'), 'model-a');
    expect(modelValueLabelOf('provider/\$max'), 'provider/\$max');
    // Split at the FIRST slash: the model half keeps slashes of its own.
    expect(modelValueLabelOf('glm/auto/glm-5.4\$fast'), 'auto/glm-5.4');
    // An empty model half falls back to the raw value (official `jvn`).
    expect(modelValueLabelOf('provider/'), 'provider/');
    expect(modelValueLabelOf('  '), '');
  });

  testWidgets('§6-21f: the band labels the stored model value, not the '
      'session-prefixed one (device 2026-12-05)', (tester) async {
    final run = workflowRunFixture(status: 'running');
    final header = launchHeader(
      run: run,
      amend: {
        'predecessorRunId': 'dwfrun-original',
        'subagentModel': {
          'from': '',
          'to': 'account:zai-individual-coding-plan/GLM-5.4\$max',
        },
        'ceiling': 14,
      },
    );
    final state = ConversationState()
      ..rows = [header]
      ..workflowRuns = WorkflowRuns(runs: [run])
      // A third-party session provider: prefixing the complete value with
      // it is the bug this case pins (it read
      // `magpie/account:zai-individual-coding-plan/GLM-5.4$max`).
      ..snapshot = {
        'config': {'provider': 'magpie', 'model': 'auto/deepseek-v4.1-flash'},
      };
    await pumpGroup(tester, [header], state: state);

    expect(
      find.text(zh('chat.workflowCard.settingsChange.model', ['GLM-5.4'])),
      findsOneWidget,
    );
    expect(find.textContaining(r'$max'), findsNothing);
    expect(find.textContaining('magpie/'), findsNothing);
  });

  testWidgets('§6-21b: two items wrap at 360dp with model first and whole '
      'items; English renders the joined sentence', (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final run = workflowRunFixture();
    final header = launchHeader(
      run: run,
      amend: {
        'subagentModel': {'from': 'model-x', 'to': ''},
        'maxConcurrency': {'from': 4, 'to': 8},
        'ceiling': 8,
        'predecessorRunId': 'p0',
      },
      startedAt: 1793700000000,
    );
    final state = ConversationState()
      ..rows = [header]
      ..workflowRuns = WorkflowRuns(runs: [run]);

    await pumpGroup(tester, [header], state: state, locale: 'zh-CN');
    final modelText = zh('chat.workflowCard.settingsChange.modelSession');
    final limitText = zh('chat.workflowCard.settingsChange.limitDefault');
    final sep = zh('chat.workflowCard.settingsChange.separator');
    // Model first, concurrency second; the first item ends with the
    // separator, the second does not.
    final texts = [
      for (final t in tester.widgetList<Text>(find.byType(Text)))
        t.data ?? '',
    ];
    final modelIndex = texts.indexWhere((t) => t.startsWith(modelText));
    final limitIndex = texts.indexWhere((t) => t.startsWith(limitText));
    expect(modelIndex, isNonNegative);
    expect(limitIndex, greaterThan(modelIndex));
    expect(texts[modelIndex], '$modelText$sep');
    expect(texts[limitIndex], limitText);

    // 360dp: line 1 = kind label + first item (ending with the separator),
    // line 2 = the second item, whole. "Second item below the first" alone
    // also holds when every segment is forced onto its own line, so pin the
    // shared first line and that no item is split.
    final kindLabel = zh('chat.workflowCard.settingsChange.kindLabel');
    final modelRect = tester.getRect(find.text(texts[modelIndex]));
    final limitRect = tester.getRect(find.text(texts[limitIndex]));
    final kindRect = tester.getRect(find.text(kindLabel));
    expect(kindRect.top, modelRect.top,
        reason: 'the kind label and the first item share line 1');
    expect(kindRect.right, lessThanOrEqualTo(modelRect.left));
    expect(limitRect.top, greaterThan(modelRect.top));
    expect(limitRect.left, lessThanOrEqualTo(modelRect.left));
    expect(lineCount(tester, texts[modelIndex]), 1,
        reason: 'the first item is not split');
    expect(lineCount(tester, texts[limitIndex]), 1,
        reason: 'the second item is not split');

    // Wide surface: nothing forces a break — the kind label and both items
    // share one line (a break only happens when the line is full).
    tester.view.physicalSize = const Size(1000, 900);
    await pumpGroup(tester, [header], state: state, locale: 'zh-CN');
    final wideKind = tester.getRect(find.text(kindLabel));
    final wideModel = tester.getRect(find.text(texts[modelIndex]));
    final wideLimit = tester.getRect(find.text(texts[limitIndex]));
    expect(wideModel.top, wideKind.top,
        reason: 'wide: the first item stays on the kind label line');
    expect(wideLimit.top, wideKind.top,
        reason: 'wide: the second item stays on the same line');
    expect(wideKind.right, lessThanOrEqualTo(wideModel.left));
    expect(wideModel.right, lessThanOrEqualTo(wideLimit.left));

    // English locks the joined copy: kind, model, separator, limit — as
    // separate Wrap texts (the sentence reads joined, the items stay whole).
    // (Both items changed; `to` below the ceiling keeps the numeric copy.)
    final enHeader = launchHeader(
      run: run,
      amend: {
        'subagentModel': {'from': 'model-x', 'to': ''},
        'maxConcurrency': {'from': 2, 'to': 4},
        'ceiling': 8,
        'predecessorRunId': 'p0',
      },
      startedAt: 1793700000000,
    )..['rowId'] = 45;
    final enState = ConversationState()
      ..rows = [enHeader]
      ..workflowRuns = WorkflowRuns(runs: [run]);
    await pumpGroup(tester, [enHeader], state: enState, locale: 'en-US');
    final enModel = en('chat.workflowCard.settingsChange.modelSession');
    final enLimit = en('chat.workflowCard.settingsChange.limit', ['4']);
    final enSep = en('chat.workflowCard.settingsChange.separator');
    expect(en('chat.workflowCard.settingsChange.kindLabel'), 'Settings changed: ');
    expect(enModel, 'subagents back on the session model');
    expect(enLimit, 'at most 4 at once');
    expect(enSep, ', ');
    expect(
      find.text(en('chat.workflowCard.settingsChange.kindLabel')),
      findsOneWidget,
    );
    expect(find.text('$enModel$enSep'), findsOneWidget);
    expect(find.text(enLimit), findsOneWidget);
  });

  testWidgets('§6-21c: the card head metrics (fill, insets, type scale)', (
    tester,
  ) async {
    final run = workflowRunFixture();
    final header = launchHeader(
      run: run,
      amend: {
        'subagentModel': {'from': '', 'to': 'model-a'},
        'predecessorRunId': 'p0',
      },
      startedAt: 1793700000000,
    );
    final state = ConversationState()
      ..rows = [header]
      ..workflowRuns = WorkflowRuns(runs: [run]);
    await pumpGroup(tester, [header], state: state);

    final band = tester.widget<Container>(
      find
          .ancestor(
            of: find.text(zh('chat.workflowCard.settingsChange.kindLabel')),
            matching: find.byType(Container),
          )
          .first,
    );
    expect(band.padding, const EdgeInsets.symmetric(horizontal: 12, vertical: 8));
    expect(band.decoration, isNull, reason: 'square: the card clips');
    expect(band.color, ZInk.accent(tester.element(find.byType(ChatTurnGroup)))
        .withValues(alpha: 0.10));

    final kindText = tester.widget<Text>(
      find.text(zh('chat.workflowCard.settingsChange.kindLabel')),
    );
    expect(kindText.style!.fontSize, ZType.sub.fontSize);
    expect(kindText.style!.fontWeight, FontWeight.w500);
    expect(
      kindText.style!.color,
      ZInk.accentText(tester.element(find.byType(ChatTurnGroup))),
    );

    final itemText = tester.widget<Text>(
      find.textContaining(zh('chat.workflowCard.settingsChange.model', ['model-a'])),
    );
    expect(itemText.style!.fontSize, ZType.sub.fontSize);
    expect(itemText.style!.color,
        ZInk.soft(tester.element(find.byType(ChatTurnGroup))));

    final tune = tester.widget<Icon>(find.byIcon(ZSymbols.tune));
    expect(tune.size, ZTile.iconSize);
    expect(tune.color,
        ZInk.accentText(tester.element(find.byType(ChatTurnGroup))));

    // The clock is the local rendering of the row's startedAt (HH:mm).
    final started = DateTime.fromMillisecondsSinceEpoch(1793700000000);
    final expectedClock =
        '${started.hour.toString().padLeft(2, '0')}:'
        '${started.minute.toString().padLeft(2, '0')}';
    final clockText = tester.widget<Text>(find.text(expectedClock));
    expect(clockText.style!.fontSize, ZType.caption.fontSize);
    expect(clockText.style!.color,
        ZInk.faint(tester.element(find.byType(ChatTurnGroup))));
    expect(clockText.style!.fontFeatures, isNotNull);
  });

  testWidgets('§6-22: a launch-less header still renders the turn header', (
    tester,
  ) async {
    final rows = [
      {'rowId': 71, 'kind': 'userInput', 'origin': 'realUser', 'text': 'ask'},
      {
        'rowId': 72,
        'kind': 'turnHeader',
        'state': 'completedSuccess',
        'activeMs': 22000,
        'startedAt': 1793700000000,
      },
      {'rowId': 73, 'kind': 'assistantText', 'text': 'answer'},
    ];
    await pumpGroup(tester, rows);

    expect(find.textContaining('已工作'), findsOneWidget);
    expect(find.text(zh('phase.completedSuccess')), findsOneWidget);
    expect(find.byType(WorkflowToolCard), findsNothing);
    expect(find.text(zh('chat.workflowCard.settingsChange.kind')), findsNothing);
  });
}
