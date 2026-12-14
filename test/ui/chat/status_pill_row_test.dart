import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/protocol/git_service.dart';
import 'package:zgo/ui/chat/git_panel.dart';
import 'package:zgo/ui/chat/status_pill_row.dart';
import 'package:zgo/ui/chat/subagent_feed.dart';
import 'package:zgo/ui/chat/timeline.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';

import '../../helpers/chat_role_fakes.dart';

StatusPillSpec _spec(String id) => StatusPillSpec(
      id: id,
      icon: ZSymbols.flag,
      label: id,
      semanticsLabel: id,
    );

List<StatusPillSpec> _specs(List<String> ids) => [for (final id in ids) _spec(id)];

StatusPillSpec _pill(
  String id,
  String label, {
  String? secondary,
  bool onTap = true,
  String? tooltip,
}) {
  return StatusPillSpec(
    id: id,
    icon: ZSymbols.flag,
    label: label,
    secondary: secondary == null ? null : TextSpan(text: secondary),
    semanticsLabel: secondary == null ? label : '$label $secondary',
    tooltip: tooltip,
    onTap: onTap ? () {} : null,
  );
}

Widget _rowApp(
  List<StatusPillSpec> pills, {
  double width = 360,
}) {
  return MaterialApp(
    home: Scaffold(
      body: Center(
        child: SizedBox(width: width, child: StatusPillRow(pills: pills)),
      ),
    ),
  );
}

Finder _pillSemantics(String label) => find.byWidgetPredicate(
      (widget) => widget is Semantics && widget.properties.label == label,
    );

Finder _pillBox(String semanticsLabel) => find.descendant(
      of: _pillSemantics(semanticsLabel),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is ConstrainedBox &&
            widget.constraints.minWidth == zTouchWidth &&
            widget.constraints.minHeight == zTouchHeight,
      ),
    );

/// Records every Git wire call and answers from [_handler] — same shape as
/// `git_panel_test.dart`'s `_FakeGit`.
class _FakeGit {
  _FakeGit(this._handler);

  final Future<dynamic> Function(String method, List<Object?> args) _handler;
  final List<(String, List<Object?>)> calls = [];

  late final GitPort port = GitPort((method, args) async {
    calls.add((method, args));
    return _handler(method, args);
  });

  List<String> get methods => [for (final call in calls) call.$1];
  int countOf(String method) => methods.where((x) => x == method).length;
}

/// The `sourceId` a `getChanges` / `getStatus` call carries, if any.
String? _sourceOf(List<Object?> args) =>
    ((args.single as Map)['sourceId']) as String?;

/// A repository with one unstaged modified file (+5/-2) on branch `main`.
Future<dynamic> _repoHandler(String method, List<Object?> args) async {
  switch (method) {
    case 'getRepositorySummary':
      return {
        'isRepository': true,
        'branchName': 'main',
        'isDirty': true,
        'headRefType': 'branch',
      };
    case 'refresh':
      return {'summary': <String, Object?>{}};
    case 'getChanges':
      // The desktop filters by source: without `sourceId` it answers the
      // unstaged / untracked / conflicted rows only.
      if (_sourceOf(args) == 'staged') return <Object?>[];
      return <Object?>[
        {
          'path': '/repo/a.dart',
          'workspaceRelativePath': 'lib/a.dart',
          'kind': 'modified',
          'section': 'unstaged',
          'added': 5,
          'removed': 2,
        },
      ];
    case 'getLocalBranches':
      return {
        'headRefType': 'branch',
        'currentBranchName': 'main',
        'branches': [
          {'name': 'main', 'isCurrent': true},
        ],
      };
    case 'getIdentity':
      return {'userName': 'Ada', 'userEmail': 'ada@example.com'};
    default:
      throw StateError('unexpected $method');
  }
}

/// A repository with a branch but no changed files at all.
Future<dynamic> _cleanRepoHandler(String method, List<Object?> args) async {
  if (method == 'getChanges') return <Object?>[];
  return _repoHandler(method, args);
}

Future<dynamic> _brokenHandler(String method, List<Object?> args) async {
  throw ChannelRpcError('not connected', null);
}

Future<dynamic> _gitUnavailableHandler(String method, List<Object?> args) async {
  if (method == 'getRepositorySummary') {
    return {
      'kind': 'not-repository',
      'isRepository': false,
      'isGitAvailable': false,
    };
  }
  throw StateError('unexpected $method');
}

GitWorkspaceController _gitController(_FakeGit fake) =>
    GitWorkspaceController(fake.port, '/repo');

ConversationState _stateWith(Map<String, dynamic> snapshot) {
  final state = ConversationState();
  _pushSnapshot(state, snapshot);
  return state;
}

void _pushSnapshot(ConversationState state, Map<String, dynamic> snapshot) {
  state.applyFrame({
    'toSeq': state.seq + 1,
    'payload': {
      'kind': 'snapshot',
      'snapshot': {
        'sessionId': 's1',
        'logEpoch': 'e1',
        'revision': state.seq + 1,
        ...snapshot,
      },
    },
  }, onGap: () {});
}

UiSettings _ui({bool gitEnabled = true, String locale = 'zh-CN'}) =>
    UiSettings()
      ..locale = locale
      ..gitToolsPanelEnabled = gitEnabled;

/// The pills row on its own, [width] wide (360dp by default), with the
/// settings provider above the navigator so modal sheets inherit the locale
/// too.
Widget _pillsApp(
  ConversationState state, {
  Key? key,
  double width = 360,
  required GitWorkspaceController git,
  SubagentFeed? feed,
  ChatPageActions? actions,
  UiSettings? settings,
  bool sideChat = false,
  bool suppressed = false,
  BackgroundActivityGate? activity,
  ({int bash, int workflow, int subagent}) Function()? runningWorkCounts,
  int unreadCompletedCount = 0,
  ({int failed, int stopped}) unreadEnded = (failed: 0, stopped: 0),
  VoidCallback? onOpenBackgroundWorks,
  Future<void> Function(String sessionId)? onPauseGoal,
  Future<void> Function(String sessionId)? onResumeGoal,
}) {
  return MaterialApp(
    builder: (context, child) => UiSettingsProvider(
      settings: settings ?? _ui(),
      child: child!,
    ),
    home: Scaffold(
      body: Align(
        alignment: Alignment.topCenter,
        child: SizedBox(
          width: width,
          child: ChatStatusPills(
            key: key,
            state: state,
            conversation: FakeConversation(RecordingCalls()),
            feed: feed,
            actions: actions,
            git: git,
            activity: activity ??
                BackgroundActivityGate(
                  window: const Duration(milliseconds: 100),
                ),
            runningWorkCounts: runningWorkCounts ??
                () => (bash: 0, workflow: 0, subagent: 0),
            unreadCompletedCount: unreadCompletedCount,
            unreadEnded: unreadEnded,
            onOpenBackgroundWorks: onOpenBackgroundWorks,
            sideChat: sideChat,
            suppressed: suppressed,
            onPauseGoal: onPauseGoal ?? (_) async {},
            onResumeGoal: onResumeGoal ?? (_) async {},
          ),
        ),
      ),
    ),
  );
}

/// A tall surface so bottom-sheet rows never fall below the default 600px
/// test viewport (the taps would miss otherwise).
void _tallView(WidgetTester tester) {
  tester.view.physicalSize = const Size(1000, 2000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

/// Pumps enough frames for the async load chain and sheet enter animations.
Future<void> _flush(WidgetTester tester, [int n = 8]) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  for (var i = 0; i < n; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

void main() {
  group('statusPillHiddenLabels', () {
    test('keeps every label when the row fits', () {
      final result = statusPillHiddenLabels(
        pills: _specs(['goal', 'todo', 'git', 'activity']),
        fullWidths: [200, 100, 150, 80],
        compactWidths: [100, 50, 80, 40],
        available: 700,
        gap: 8,
      );
      expect(result.hidden, isEmpty);
      expect(result.goalMaxWidth, 200);
    });

    test('keeps every label when the goal concedes and the row fits', () {
      final result = statusPillHiddenLabels(
        pills: _specs(['goal', 'todo']),
        fullWidths: [400, 104],
        compactWidths: [100, 44],
        available: 336,
        gap: 4,
      );
      // 336 - 104 - 4 = 228, above the 96 floor.
      expect(result.hidden, isEmpty);
      expect(result.goalMaxWidth, 228);
    });

    test('hides activity then git in order and stops as soon as it fits', () {
      final result = statusPillHiddenLabels(
        pills: _specs(['goal', 'todo', 'git', 'activity']),
        fullWidths: [300, 60, 120, 100],
        compactWidths: [200, 44, 50, 45],
        available: 280,
        gap: 4,
      );
      expect(result.hidden, {'activity', 'git'});
      // The goal stays at its 96dp concession, it does not grow back into
      // the room the hidden labels freed.
      expect(result.goalMaxWidth, 96);
    });

    test('hides labels in the same order without a goal', () {
      final result = statusPillHiddenLabels(
        pills: _specs(['todo', 'git', 'activity']),
        fullWidths: [104, 120, 80],
        compactWidths: [44, 44, 44],
        available: 220,
        gap: 4,
      );
      expect(result.hidden, {'activity', 'git'});
      expect(result.goalMaxWidth, isNull);
    });

    test('hides a non-goal label that alone exceeds the 256dp cap', () {
      final result = statusPillHiddenLabels(
        pills: _specs(['todo', 'git']),
        fullWidths: [104, 300],
        compactWidths: [44, 44],
        available: 600,
        gap: 4,
      );
      expect(result.hidden, {'git'});
      expect(result.goalMaxWidth, isNull);
    });

    test('a goal wider than the cap keeps its label and caps at 256', () {
      final result = statusPillHiddenLabels(
        pills: _specs(['goal']),
        fullWidths: [400],
        compactWidths: [100],
        available: 600,
        gap: 4,
      );
      expect(result.hidden, isEmpty);
      expect(result.goalMaxWidth, 256);
    });

    test('a lone goal takes its natural layout width', () {
      final result = statusPillHiddenLabels(
        pills: _specs(['goal']),
        fullWidths: [200],
        compactWidths: [100],
        available: 336,
        gap: 4,
      );
      expect(result.hidden, isEmpty);
      expect(result.goalMaxWidth, 200);
    });

    test('after all three labels hide the goal may drop below 96 but not 44',
        () {
      final result = statusPillHiddenLabels(
        pills: _specs(['goal', 'todo', 'git', 'activity']),
        fullWidths: [256, 104, 219, 97],
        compactWidths: [233, 77, 103, 51],
        available: 336,
        gap: 4,
      );
      expect(result.hidden, {'todo', 'git', 'activity'});
      // 336 - 12 - (77 + 103 + 51) = 93.
      expect(result.goalMaxWidth, 93);
    });

    test('the all-hidden goal floor is 44 even when nothing fits', () {
      final result = statusPillHiddenLabels(
        pills: _specs(['goal', 'todo', 'git', 'activity']),
        fullWidths: [256, 104, 219, 97],
        compactWidths: [233, 77, 103, 51],
        available: 100,
        gap: 4,
      );
      expect(result.hidden, {'todo', 'git', 'activity'});
      expect(result.goalMaxWidth, 44);
    });

    test('widths below the 44dp touch floor are measured as 44dp', () {
      final goal = statusPillHiddenLabels(
        pills: _specs(['goal']),
        fullWidths: [20],
        compactWidths: [10],
        available: 100,
        gap: 4,
      );
      expect(goal.hidden, isEmpty);
      expect(goal.goalMaxWidth, 44);

      final todo = statusPillHiddenLabels(
        pills: _specs(['todo']),
        fullWidths: [10],
        compactWidths: [10],
        available: 100,
        gap: 4,
      );
      expect(todo.hidden, isEmpty);
      expect(todo.goalMaxWidth, isNull);
    });

    test('an empty pill list yields no hidden labels and no goal cap', () {
      final result = statusPillHiddenLabels(
        pills: const [],
        fullWidths: const [],
        compactWidths: const [],
        available: 336,
        gap: 4,
      );
      expect(result.hidden, isEmpty);
      expect(result.goalMaxWidth, isNull);
    });
  });

  group('StatusPillRow', () {
    testWidgets('an empty list takes no height', (tester) async {
      await tester.pumpWidget(_rowApp(const []));
      expect(tester.getSize(find.byType(StatusPillRow)).height, 0);
    });

    testWidgets('every pill lays out at least 44x48', (tester) async {
      final pills = [
        _pill('goal', '目标'),
        _pill('todo', '待办'),
        _pill('git', '干净'),
        _pill('activity', '活跃中'),
      ];
      await tester.pumpWidget(_rowApp(pills));
      for (final label in ['目标', '待办', '干净', '活跃中']) {
        final size = tester.getSize(_pillBox(label));
        expect(size.width, greaterThanOrEqualTo(zTouchWidth));
        expect(size.height, greaterThanOrEqualTo(zTouchHeight));
      }
    });

    testWidgets('centers a narrow row inside the available width',
        (tester) async {
      await tester.pumpWidget(_rowApp([_pill('todo', '待办')]));
      final ink = find
          .ancestor(of: find.text('待办'), matching: find.byType(InkWell))
          .first;
      expect(
        tester.getCenter(ink).dx,
        tester.getCenter(find.byType(StatusPillRow)).dx,
      );
    });

    testWidgets('a hidden label without secondary lays out at 44dp',
        (tester) async {
      final label = '干净' * 30;
      await tester.pumpWidget(_rowApp([_pill('git', label)]));
      expect(find.text(label), findsNothing, reason: 'self width > 256dp');
      expect(tester.getSize(_pillBox(label)).width, zTouchWidth);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'four pills at 360dp hide the three labels, drop the goal elapsed, '
        'never overflow and never scroll', (tester) async {
      final goalLabel = '目标标题' * 10;
      const goalSecondary = '已运行 19 分 46 秒';
      final pills = [
        _pill('goal', goalLabel, secondary: goalSecondary),
        _pill('todo', '处理中' * 3, secondary: '3/5'),
        _pill('git', '干净'),
        _pill('activity', '活跃中', secondary: '2'),
      ];
      await tester.pumpWidget(_rowApp(pills));

      expect(find.text(goalLabel), findsOneWidget);
      final goalText = tester.widget<Text>(find.text(goalLabel));
      expect(goalText.maxLines, 1);
      expect(goalText.overflow, TextOverflow.ellipsis);
      // The goal cap is below its title-less secondary floor, so the elapsed
      // copy gives way to the title; the semantics label still carries it.
      expect(find.text(goalSecondary), findsNothing);
      expect(_pillSemantics('$goalLabel $goalSecondary'), findsOneWidget);

      expect(find.text('处理中' * 3), findsNothing);
      expect(find.text('干净'), findsNothing);
      expect(find.text('活跃中'), findsNothing);

      final scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byType(StatusPillRow),
          matching: find.byType(Scrollable),
        ),
      );
      expect(scrollable.position.maxScrollExtent, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a long goal title ellipsizes inside the 256dp cap',
        (tester) async {
      final label = '目标标题' * 10;
      await tester.pumpWidget(_rowApp([_pill('goal', label)]));
      final text = tester.widget<Text>(find.text(label));
      expect(text.maxLines, 1);
      expect(text.overflow, TextOverflow.ellipsis);
      expect(tester.getSize(_pillBox(label)).width, 256);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a goal plus a todo keeps both labels at 360dp',
        (tester) async {
      final goalLabel = '目标标题' * 10;
      await tester.pumpWidget(_rowApp([
        _pill('goal', goalLabel),
        _pill('todo', '处理中', secondary: '3/5'),
      ]));
      expect(find.text(goalLabel), findsOneWidget);
      expect(find.text('处理中'), findsOneWidget);
      expect(find.text('3/5'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('1.3x text scaling does not overflow', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(_rowApp([
        _pill('goal', '目标标题'),
        _pill('todo', '处理中', secondary: '3/5'),
        _pill('git', '干净'),
        _pill('activity', '活跃中', secondary: '2'),
      ]));
      expect(tester.takeException(), isNull);
    });

    testWidgets('a letter-spacing override neither overflows nor scrolls',
        (tester) async {
      // Text.build merges the system letter-spacing override into its style;
      // the width measurement must do the same or the pill's inner Row
      // overflows for users who enabled the setting (check C-04).
      tester.platformDispatcher.letterSpacingOverrideTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearLetterSpacingOverrideTestValue);
      await tester.pumpWidget(_rowApp([
        _pill('goal', '目标标题'),
        _pill('todo', '处理中', secondary: '3/5'),
        _pill('git', '干净'),
        _pill('activity', '活跃中', secondary: '2'),
      ]));
      expect(tester.takeException(), isNull);
      final scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byType(StatusPillRow),
          matching: find.byType(Scrollable),
        ),
      );
      expect(scrollable.position.maxScrollExtent, 0);
    });

    testWidgets('a word-spacing override neither overflows nor scrolls',
        (tester) async {
      // Same failure mode as the letter-spacing case (check N-01): the
      // measurement must merge the system word spacing too, or the compact
      // git / activity pills overflow their inner Row once the label with
      // spaces is hidden. Copies carry spaces so the override has an effect.
      tester.platformDispatcher.wordSpacingOverrideTestValue = 4.0;
      addTearDown(tester.platformDispatcher.clearWordSpacingOverrideTestValue);
      await tester.pumpWidget(_rowApp([
        _pill('goal', '目 标 标题', secondary: '已运行 19 分 46 秒'),
        _pill('todo', '处理 中', secondary: '3/5'),
        _pill('git', '干净'),
        _pill('activity', '活跃 中', secondary: '2 项'),
      ]));
      expect(tester.takeException(), isNull);
      final scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byType(StatusPillRow),
          matching: find.byType(Scrollable),
        ),
      );
      expect(scrollable.position.maxScrollExtent, 0);
    });

    group('semantics node', () {
      testWidgets('reads the label once and owns the tap and tooltip',
          (tester) async {
        final handle = tester.ensureSemantics();
        await tester.pumpWidget(_rowApp([
          _pill('todo', '处理中', secondary: '3/5', tooltip: '长按查看步骤'),
          _pill('git', '干净', onTap: false),
        ]));

        // A tappable pill: one node carrying the full label, the button flag,
        // the tap action and the tooltip — no inner text read twice.
        final todoNode = tester.getSemantics(_pillSemantics('处理中 3/5'));
        final todoData = todoNode.getSemanticsData();
        expect(todoData.label, '处理中 3/5');
        expect(todoData.tooltip, '长按查看步骤');
        expect(
          todoNode,
          matchesSemantics(
            label: '处理中 3/5',
            tooltip: '长按查看步骤',
            isButton: true,
            hasTapAction: true,
          ),
        );

        // A display-only pill: same complete label, but neither a button nor
        // carrying a tap action.
        final gitNode = tester.getSemantics(_pillSemantics('干净'));
        final gitData = gitNode.getSemanticsData();
        expect(gitData.label, '干净');
        expect(gitData.tooltip, isEmpty);
        expect(
          gitNode,
          matchesSemantics(
            label: '干净',
            isButton: false,
            hasTapAction: false,
          ),
        );
        handle.dispose();
      });

      testWidgets('a hidden label is not built and the node label stays whole',
          (tester) async {
        // 60dp wide: inner width 36dp; the compact pill is 51dp, so the label
        // hides and the row must scroll instead of overflowing.
        final handle = tester.ensureSemantics();
        await tester.pumpWidget(_rowApp(
          [_pill('activity', '活跃中', secondary: '2')],
          width: 60,
        ));
        expect(find.text('活跃中'), findsNothing);
        expect(_pillSemantics('活跃中 2'), findsOneWidget);
        final node = tester.getSemantics(_pillSemantics('活跃中 2'));
        expect(node.getSemanticsData().label, '活跃中 2');
        expect(
          node,
          matchesSemantics(label: '活跃中 2', isButton: true, hasTapAction: true),
        );
        expect(
          tester.getSize(_pillBox('活跃中 2')).width,
          greaterThan(zTouchWidth),
        );
        expect(tester.takeException(), isNull);
        handle.dispose();
      });
    });

    testWidgets('a null onTap paints no button and ignores taps',
        (tester) async {
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(_rowApp([
        _pill('todo', '待办', onTap: false),
      ]));
      expect(
        find.descendant(
          of: find.byType(StatusPillRow),
          matching: find.byType(InkWell),
        ),
        findsNothing,
      );
      final node = tester.getSemantics(_pillSemantics('待办'));
      expect(node.getSemanticsData().label, '待办');
      expect(
        node,
        matchesSemantics(label: '待办', isButton: false, hasTapAction: false),
      );
      await tester.tap(find.text('待办'));
      expect(tester.takeException(), isNull);
      handle.dispose();
    });
  });

  group('ChatStatusPills', () {
    Map<String, dynamic> goal({
      String title = '登录页',
      String status = 'active',
      int seconds = 0,
    }) =>
        {
          'summaryTitle': title,
          'objective': title,
          'status': status,
          'timeUsedSeconds': seconds,
        };

    Map<String, dynamic> plan(List<Map<String, dynamic>> items) => {
          'plan': {'items': items},
        };

    testWidgets('an active goal carries the elapsed copy', (tester) async {
      final state = _stateWith({'goal': goal(seconds: 1186)});
      await tester.pumpWidget(_pillsApp(
        state,
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
      ));
      await tester.pump();

      expect(find.text('登录页'), findsOneWidget);
      expect(find.text('已运行 19 分 46 秒'), findsOneWidget);
      expect(find.byIcon(ZSymbols.flag), findsOneWidget);
    });

    testWidgets('an active goal without elapsed time carries no secondary',
        (tester) async {
      final state = _stateWith({'goal': goal()});
      await tester.pumpWidget(_pillsApp(
        state,
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
      ));
      await tester.pump();

      expect(find.text('登录页'), findsOneWidget);
      expect(find.textContaining('已运行'), findsNothing);
    });

    testWidgets('the other goal states show their own copy', (tester) async {
      final state = _stateWith({'goal': goal(status: 'paused')});
      await tester.pumpWidget(_pillsApp(
        state,
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
      ));
      await tester.pump();

      expect(find.text('已暂停'), findsOneWidget);
      const expected = {
        'verifying': '验证中',
        'notSatisfied': '未达成',
        'failed': '失败',
      };
      for (final entry in expected.entries) {
        _pushSnapshot(state, {
          'goal': goal(status: entry.key, seconds: 1186),
        });
        await tester.pump();
        expect(find.text(entry.value), findsOneWidget);
        // The elapsed copy belongs to the active state only.
        expect(find.textContaining('已运行'), findsNothing);
      }
    });

    testWidgets('a goal without a title hides the whole pill', (tester) async {
      final state = _stateWith({
        'goal': {
          'summaryTitle': '',
          'objective': ' ',
          'status': 'active',
          'timeUsedSeconds': 1186,
        },
      });
      await tester.pumpWidget(_pillsApp(
        state,
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
      ));
      await tester.pump();

      expect(find.byIcon(ZSymbols.flag), findsNothing);
      expect(tester.getSize(find.byType(StatusPillRow)).height, 0);
    });

    testWidgets('a verified goal shows the success check and no copy',
        (tester) async {
      final state = _stateWith({
        'goal': goal(status: 'verified', seconds: 1186),
      });
      await tester.pumpWidget(_pillsApp(
        state,
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
      ));
      await tester.pump();

      expect(find.text('登录页'), findsOneWidget);
      expect(find.byIcon(ZSymbols.check_circle), findsOneWidget);
      expect(find.textContaining('已运行'), findsNothing);
    });

    testWidgets('the todo pill follows plan.items in its three states',
        (tester) async {
      final state = _stateWith(plan([
        {'id': 'a', 'content': '第一步', 'status': 'completed'},
        {'id': 'b', 'content': '第二步', 'status': 'inProgress'},
        {'id': 'c', 'content': '第三步', 'status': 'pending'},
      ]));
      await tester.pumpWidget(_pillsApp(
        state,
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
      ));
      await tester.pump();

      // No goal in the snapshot: the todo pill stands on its own.
      expect(find.byIcon(ZSymbols.flag), findsNothing);
      expect(find.text('处理中'), findsOneWidget);
      expect(find.text('1/3'), findsOneWidget);
      expect(find.byIcon(ZSymbols.checklist), findsOneWidget);

      _pushSnapshot(state, plan([
        {'id': 'a', 'content': '第一步', 'status': 'completed'},
        {'id': 'b', 'content': '第二步', 'status': 'completed'},
      ]));
      await tester.pump();
      expect(find.text('已完成'), findsOneWidget);
      expect(find.text('2/2'), findsOneWidget);
      expect(find.byIcon(ZSymbols.check_circle), findsOneWidget);

      _pushSnapshot(state, plan([
        {'id': 'a', 'content': '第一步', 'status': 'pending'},
      ]));
      await tester.pump();
      expect(find.text('待处理'), findsOneWidget);
      expect(find.text('0/1'), findsOneWidget);
      expect(find.byIcon(ZSymbols.checklist), findsOneWidget);
    });

    testWidgets('the change pill reports a dirty repository', (tester) async {
      final git = _gitController(_FakeGit(_repoHandler));
      await git.reload();
      await tester.pumpWidget(_pillsApp(_stateWith(const {}), git: git));
      await _flush(tester);

      expect(find.text('1 个文件已更改'), findsOneWidget);
      expect(find.text('+5 -2'), findsOneWidget);
      expect(find.byIcon(ZSymbols.account_tree), findsOneWidget);
    });

    testWidgets('a clean repository keeps the change pill', (tester) async {
      final git = _gitController(_FakeGit(_cleanRepoHandler));
      await git.reload();
      await tester.pumpWidget(_pillsApp(_stateWith(const {}), git: git));
      await _flush(tester);

      expect(find.text('干净'), findsOneWidget);
      expect(find.byIcon(ZSymbols.account_tree), findsOneWidget);
    });

    testWidgets('a failed read surfaces the error pill', (tester) async {
      final git = _gitController(_FakeGit(_brokenHandler));
      await tester.pumpWidget(_pillsApp(_stateWith(const {}), git: git));
      await _flush(tester);

      expect(find.text('无法加载 Git 改动'), findsOneWidget);
      expect(find.byIcon(ZSymbols.error), findsOneWidget);
    });

    testWidgets('a missing Git install surfaces the unavailable pill',
        (tester) async {
      final git = _gitController(_FakeGit(_gitUnavailableHandler));
      await tester.pumpWidget(_pillsApp(_stateWith(const {}), git: git));
      await _flush(tester);

      expect(find.text('Git 不可用'), findsOneWidget);
    });

    testWidgets('the settings switch off hides the change pill and issues no '
        'Git read', (tester) async {
      final fake = _FakeGit(_cleanRepoHandler);
      final git = _gitController(fake);

      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: git,
        settings: _ui(gitEnabled: false),
      ));
      await _flush(tester);

      expect(find.text('干净'), findsNothing);
      expect(fake.calls, isEmpty);
    });

    testWidgets('the goal pill opens the goal sheet', (tester) async {
      _tallView(tester);
      final state = _stateWith({'goal': goal()});
      await tester.pumpWidget(_pillsApp(
        state,
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
      ));
      await tester.pump();

      await tester.tap(find.text('登录页'));
      await _flush(tester);

      expect(find.text('目标'), findsOneWidget);
      expect(find.byIcon(ZSymbols.pause), findsOneWidget);
    });

    testWidgets('the todo pill opens the plan steps sheet', (tester) async {
      _tallView(tester);
      final state = _stateWith(plan([
        {'id': 'a', 'content': '第一步', 'status': 'completed'},
        {'id': 'b', 'content': '第二步', 'status': 'inProgress'},
      ]));
      await tester.pumpWidget(_pillsApp(
        state,
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
      ));
      await tester.pump();

      await tester.tap(find.text('处理中'));
      await _flush(tester);

      expect(find.text('第一步'), findsOneWidget);
      expect(find.text('第二步'), findsOneWidget);
    });

    testWidgets('the change pill opens the Git sheet with its three entries',
        (tester) async {
      _tallView(tester);
      final git = _gitController(_FakeGit(_repoHandler));
      await git.reload();
      await tester.pumpWidget(_pillsApp(_stateWith(const {}), git: git));
      await _flush(tester);

      await tester.tap(find.text('1 个文件已更改'));
      await _flush(tester);

      expect(find.text('Git 工具'), findsOneWidget);
      expect(find.text('更改'), findsOneWidget);
      expect(find.text('main'), findsOneWidget);
      expect(find.text('提交或推送'), findsOneWidget);
    });

    testWidgets('the goal sheet pause and resume call the page wrapper once',
        (tester) async {
      _tallView(tester);
      final paused = <String>[];
      final resumed = <String>[];
      final state = _stateWith({'goal': goal()});
      await tester.pumpWidget(_pillsApp(
        state,
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
        onPauseGoal: (sessionId) async => paused.add(sessionId),
        onResumeGoal: (sessionId) async => resumed.add(sessionId),
      ));
      await tester.pump();

      await tester.tap(find.text('登录页'));
      await _flush(tester);
      await tester.tap(find.byIcon(ZSymbols.pause));
      await tester.pump();
      expect(paused, ['s1']);
      expect(resumed, isEmpty);

      _pushSnapshot(state, {'goal': goal(status: 'paused')});
      await tester.pump();
      await tester.tap(find.byIcon(ZSymbols.play_arrow));
      await tester.pump();
      expect(resumed, ['s1']);
    });

    testWidgets('the goal sheet keeps a running agent tappable after the host '
        'rebuilds', (tester) async {
      _tallView(tester);
      final state = _stateWith({
        'goal': goal(),
        'subagents': {
          'childSessionIds': ['c1'],
          'running': [
            {
              'childSessionId': 'c1',
              'agentId': 'a1',
              'title': '子智能体甲',
              'status': 'running',
            },
          ],
        },
      });
      final feed =
          SubagentFeed(conversation: FakeConversation(RecordingCalls()));
      addTearDown(feed.dispose);
      final opened = <String?>[];
      final actions = ChatPageActions(
        openSubagent: (context, feed,
            {required childSessionId,
            title,
            subagentType,
            workId,
            parentSessionId,
            running = false,
            confirmWindow,
            stopControl}) {
          Navigator.of(context);
          opened.add(childSessionId);
        },
      );

      Widget app(Key key) => _pillsApp(
            state,
            key: key,
            git: _gitController(_FakeGit(_cleanRepoHandler)),
            settings: _ui(gitEnabled: false),
            feed: feed,
            actions: actions,
          );

      await tester.pumpWidget(app(const ValueKey('pills-0')));
      await tester.pump();
      await tester.tap(find.text('登录页'));
      await _flush(tester);
      expect(find.text('目标'), findsOneWidget);
      expect(find.text('子智能体甲'), findsOneWidget);

      await tester.pumpWidget(app(const ValueKey('pills-1')));
      await _flush(tester);
      expect(find.text('子智能体甲'), findsOneWidget);

      await tester.tap(find.text('子智能体甲'));
      await _flush(tester);
      expect(opened, ['c1']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a side chat keeps the goal pill but drops its tap',
        (tester) async {
      final git = _gitController(_FakeGit(_cleanRepoHandler));
      await git.reload();
      final state = _stateWith({
        'goal': goal(),
        'plan': {
          'items': [
            {'id': 'a', 'content': '第一步', 'status': 'completed'},
            {'id': 'b', 'content': '第二步', 'status': 'inProgress'},
            {'id': 'c', 'content': '第三步', 'status': 'pending'},
          ],
        },
      });

      await tester.pumpWidget(_pillsApp(state, git: git));
      await _flush(tester);
      expect(find.text('登录页'), findsOneWidget);
      expect(find.text('处理中'), findsOneWidget);
      expect(find.text('干净'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(_pillsApp(state, git: git, sideChat: true));
      await _flush(tester);
      expect(find.text('登录页'), findsOneWidget);
      expect(find.text('处理中'), findsOneWidget);
      expect(find.text('干净'), findsOneWidget);

      await tester.tap(find.text('登录页'));
      await _flush(tester);
      expect(find.text('目标'), findsNothing);
      expect(find.byIcon(ZSymbols.pause), findsNothing);
    });

    testWidgets('a side chat keeps the activity pill copy, tooltip and aria',
        (tester) async {
      final git = _gitController(_FakeGit(_cleanRepoHandler));
      await git.reload();
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      final state = _stateWith({
        'goal': goal(),
        'plan': {
          'items': [
            {'id': 'a', 'content': '第一步', 'status': 'completed'},
            {'id': 'b', 'content': '第二步', 'status': 'inProgress'},
            {'id': 'c', 'content': '第三步', 'status': 'pending'},
          ],
        },
      });
      const aria =
          '打开运行中的后台任务：Bash 1 个，工作流 0 个，子智能体 0 个，共 1 个';
      void expectActivityCopy() {
        expect(find.text('活跃中'), findsOneWidget);
        expect(find.byTooltip('运行中的终端'), findsOneWidget);
        expect(_pillSemantics(aria), findsOneWidget);
      }

      // 640dp keeps all four labels: at 360dp the activity label is the
      // first to hide, so there would be no copy to compare.
      await tester.pumpWidget(_pillsApp(
        state,
        width: 640,
        git: git,
        activity: gate,
        runningWorkCounts: () => (bash: 1, workflow: 0, subagent: 0),
      ));
      await _flush(tester);
      expectActivityCopy();

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(_pillsApp(
        state,
        width: 640,
        git: git,
        sideChat: true,
        activity: gate,
        runningWorkCounts: () => (bash: 1, workflow: 0, subagent: 0),
      ));
      await _flush(tester);
      expectActivityCopy();
    });

    testWidgets('the five goal capsule copies are real English',
        (tester) async {
      final state = _stateWith({'goal': goal(seconds: 1186)});
      await tester.pumpWidget(_pillsApp(
        state,
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false, locale: 'en-US'),
      ));
      await tester.pump();

      expect(find.text('Elapsed 19m 46s'), findsOneWidget);
      const expected = {
        'paused': 'Paused',
        'verifying': 'Verifying',
        'notSatisfied': 'Not achieved',
        'failed': 'Failed',
      };
      for (final entry in expected.entries) {
        _pushSnapshot(state, {'goal': goal(status: entry.key)});
        await tester.pump();
        expect(find.text(entry.value), findsOneWidget);
      }
    });

    testWidgets('the activity pill shows while work is running',
        (tester) async {
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
        activity: gate,
        runningWorkCounts: () => (bash: 1, workflow: 0, subagent: 1),
      ));
      await tester.pump();

      expect(find.text('活跃中'), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
      expect(find.byIcon(ZSymbols.smart_toy), findsOneWidget);
    });

    testWidgets('completed activities alone keep the pill with their count',
        (tester) async {
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
        activity: gate,
        unreadCompletedCount: 3,
      ));
      await tester.pump();

      expect(find.text('已完成 3 项'), findsOneWidget);
      expect(find.byTooltip('打开已完成的后台任务'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Semantics &&
              w.properties.label == '打开后台任务：已完成 3 项',
        ),
        findsOneWidget,
      );
      expect(find.byIcon(ZSymbols.smart_toy), findsOneWidget);
    });

    testWidgets('running and completed counts share one pill', (tester) async {
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
        activity: gate,
        runningWorkCounts: () => (bash: 1, workflow: 0, subagent: 0),
        unreadCompletedCount: 2,
      ));
      await tester.pump();

      expect(find.text('运行中 1 · 已完成 2'), findsOneWidget);
      expect(find.byTooltip('打开运行中与已完成的后台任务'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Semantics &&
              w.properties.label == '打开后台任务：运行中 1 个，已完成 2 项',
        ),
        findsOneWidget,
      );
    });

    testWidgets('the completed copy is real English', (tester) async {
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false, locale: 'en-US'),
        activity: gate,
        unreadCompletedCount: 3,
      ));
      await tester.pump();

      expect(find.text('3 completed'), findsOneWidget);
      expect(find.byTooltip('Open completed background tasks'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Semantics &&
              w.properties.label == 'Open background tasks: 3 completed',
        ),
        findsOneWidget,
      );
    });

    testWidgets('§9-19 no running work and two failures show the failed copy '
        'with matching aria and tooltip', (tester) async {
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
        activity: gate,
        unreadEnded: (failed: 2, stopped: 0),
      ));
      await tester.pump();

      expect(find.text('失败 2 项'), findsOneWidget);
      expect(find.byTooltip('打开失败的后台任务'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Semantics &&
              w.properties.label == '打开后台任务：失败 2 项',
        ),
        findsOneWidget,
      );
      expect(find.byIcon(ZSymbols.smart_toy), findsOneWidget);
    });

    testWidgets('§9-20 no running work, one stop and no unseen completion '
        'show active + stopped', (tester) async {
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
        activity: gate,
        unreadEnded: (failed: 0, stopped: 1),
      ));
      await tester.pump();

      expect(find.text('活跃'), findsOneWidget);
      expect(find.text('已停止'), findsOneWidget);
      expect(find.byTooltip('打开已停止的后台任务'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Semantics &&
              w.properties.label == '打开后台任务：活跃，已停止',
        ),
        findsOneWidget,
      );
    });

    testWidgets('§9-21 a failure outranks unseen completions', (tester) async {
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
        activity: gate,
        unreadCompletedCount: 3,
        unreadEnded: (failed: 1, stopped: 0),
      ));
      await tester.pump();

      expect(find.text('失败 1 项'), findsOneWidget);
      expect(find.textContaining('已完成'), findsNothing);
      expect(find.byTooltip('打开失败的后台任务'), findsOneWidget);
    });

    testWidgets('§9-22 unseen completions outrank a lone stop', (tester) async {
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
        activity: gate,
        unreadCompletedCount: 2,
        unreadEnded: (failed: 0, stopped: 1),
      ));
      await tester.pump();

      expect(find.text('已完成 2 项'), findsOneWidget);
      expect(find.text('已停止'), findsNothing);
      expect(find.byTooltip('打开已完成的后台任务'), findsOneWidget);
    });

    testWidgets('§9-23 running work keeps the running shape despite a failure',
        (tester) async {
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
        activity: gate,
        runningWorkCounts: () => (bash: 1, workflow: 0, subagent: 0),
        unreadEnded: (failed: 2, stopped: 0),
      ));
      await tester.pump();

      expect(find.text('活跃中'), findsOneWidget);
      expect(find.text('1'), findsOneWidget);
      expect(find.text('失败 2 项'), findsNothing);
      expect(find.byTooltip('运行中的终端'), findsOneWidget);
    });

    testWidgets('§9-24 the two new shapes and the mixed shape are real English',
        (tester) async {
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false, locale: 'en-US'),
        activity: gate,
        unreadEnded: (failed: 2, stopped: 0),
      ));
      await tester.pump();

      expect(find.text('2 failed'), findsOneWidget);
      expect(find.byTooltip('Open failed background tasks'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Semantics &&
              w.properties.label == 'Open background tasks: 2 failed',
        ),
        findsOneWidget,
      );

      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false, locale: 'en-US'),
        activity: gate,
        unreadEnded: (failed: 0, stopped: 1),
      ));
      await tester.pump();

      expect(find.text('Active'), findsOneWidget);
      expect(find.text('Stopped'), findsOneWidget);
      expect(find.byTooltip('Open stopped background tasks'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Semantics &&
              w.properties.label == 'Open background tasks: active, stopped',
        ),
        findsOneWidget,
      );

      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false, locale: 'en-US'),
        activity: gate,
        runningWorkCounts: () => (bash: 1, workflow: 0, subagent: 0),
        unreadCompletedCount: 2,
      ));
      await tester.pump();

      // The English mixed copy measures 308dp — past the 256dp per-pill cap,
      // so the pre-existing label-hiding rule drops its visible label (and
      // the mixed form has no secondary to fall back on). The copy is still
      // the translated one: assert it on the spec, plus the semantics label
      // and the tooltip that stay whole.
      final activity = tester
          .widget<StatusPillRow>(find.byType(StatusPillRow))
          .pills
          .singleWhere((p) => p.id == 'activity');
      expect(activity.label, 'Active 1 · 2 completed');
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Semantics &&
              w.properties.label ==
                  'Open background tasks: 1 running, 2 completed',
        ),
        findsOneWidget,
      );
      expect(
        find.byTooltip('Open running and completed background tasks'),
        findsOneWidget,
      );
    });

    testWidgets('§9-25 failures alone make the activity pill visible',
        (tester) async {
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
        activity: gate,
        unreadEnded: (failed: 1, stopped: 0),
      ));
      await tester.pump();

      expect(gate.visible, isTrue);
      expect(find.text('失败 1 项'), findsOneWidget);
    });

    testWidgets('the activity pill holds through the destroy window',
        (tester) async {
      var counts = (bash: 1, workflow: 0, subagent: 0);
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      final state = _stateWith(const {});
      await tester.pumpWidget(_pillsApp(
        state,
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
        activity: gate,
        runningWorkCounts: () => counts,
      ));
      await tester.pump();
      expect(find.text('活跃中'), findsOneWidget);

      counts = (bash: 0, workflow: 0, subagent: 0);
      _pushSnapshot(state, const {});
      await tester.pump();
      expect(find.text('活跃中'), findsOneWidget);
      expect(find.text('0'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('活跃中'), findsOneWidget);
      expect(find.text('0'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text('活跃中'), findsNothing);
      expect(find.byIcon(ZSymbols.smart_toy), findsNothing);
    });

    testWidgets('the activity pill leaves after the destroy window',
        (tester) async {
      var counts = (bash: 0, workflow: 2, subagent: 0);
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 80),
      );
      addTearDown(gate.dispose);
      final state = _stateWith(const {});
      await tester.pumpWidget(_pillsApp(
        state,
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
        activity: gate,
        runningWorkCounts: () => counts,
      ));
      await tester.pump();
      expect(find.byTooltip('打开运行中的工作流'), findsOneWidget);

      counts = (bash: 0, workflow: 0, subagent: 0);
      _pushSnapshot(state, const {});
      await tester.pump();
      // The window keeps the pill (and the old zero-kind tooltip fallback).
      expect(find.byTooltip('打开运行中的智能体'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 81));
      expect(find.text('活跃中'), findsNothing);
      expect(find.byIcon(ZSymbols.smart_toy), findsNothing);
    });

    testWidgets('a host rebuild inside the window keeps the activity pill',
        (tester) async {
      var counts = (bash: 1, workflow: 0, subagent: 0);
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      final state = _stateWith(const {});

      Widget app(Key key) => _pillsApp(
            state,
            key: key,
            git: _gitController(_FakeGit(_cleanRepoHandler)),
            settings: _ui(gitEnabled: false),
            activity: gate,
            runningWorkCounts: () => counts,
          );

      await tester.pumpWidget(app(const ValueKey('pills-0')));
      await tester.pump();
      expect(find.text('活跃中'), findsOneWidget);

      counts = (bash: 0, workflow: 0, subagent: 0);
      _pushSnapshot(state, const {});
      await tester.pump();
      expect(find.text('活跃中'), findsOneWidget);

      // A fresh host State (the keyboard-swap shape) with the same
      // page-owned gate: the window keeps running instead of restarting.
      await tester.pumpWidget(app(const ValueKey('pills-1')));
      await tester.pump();
      expect(find.text('活跃中'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 101));
      expect(find.text('活跃中'), findsNothing);
    });

    testWidgets('a suppressed row paints nothing and still reconciles the gate',
        (tester) async {
      var counts = (bash: 1, workflow: 0, subagent: 0);
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      final state = _stateWith(plan([
        {'id': 'a', 'content': '第一步', 'status': 'pending'},
      ]));

      Widget app(bool suppressed) => _pillsApp(
            state,
            git: _gitController(_FakeGit(_cleanRepoHandler)),
            settings: _ui(gitEnabled: false),
            activity: gate,
            runningWorkCounts: () => counts,
            suppressed: suppressed,
          );

      await tester.pumpWidget(app(false));
      await tester.pump();
      expect(find.text('待处理'), findsOneWidget);
      expect(find.byIcon(ZSymbols.smart_toy), findsOneWidget);

      // The keyboard-open mount: every pill is gone and the row takes no
      // height, but the widget itself stays in the tree.
      await tester.pumpWidget(app(true));
      await tester.pump();
      expect(find.byType(ChatStatusPills), findsOneWidget);
      expect(tester.getSize(find.byType(StatusPillRow)).height, 0);
      expect(find.text('待处理'), findsNothing);
      expect(find.byIcon(ZSymbols.smart_toy), findsNothing);

      // Work ends while nothing is painted: the destroy window still starts.
      counts = (bash: 0, workflow: 0, subagent: 0);
      _pushSnapshot(state, plan([
        {'id': 'a', 'content': '第一步', 'status': 'pending'},
      ]));
      await tester.pump();
      expect(gate.visible, isTrue);
      await tester.pump(const Duration(milliseconds: 50));
      expect(gate.visible, isTrue);

      // Back on the keyboard-closed mount mid-window: the pill returns and
      // the window was not restarted by it.
      await tester.pumpWidget(app(false));
      await tester.pump();
      expect(find.byIcon(ZSymbols.smart_toy), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.byIcon(ZSymbols.smart_toy), findsNothing);
      expect(gate.visible, isFalse);
    });

    testWidgets('the activity tooltip and aria keep the four-kind wording',
        (tester) async {
      var counts = (bash: 1, workflow: 0, subagent: 0);
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      final state = _stateWith(const {});
      await tester.pumpWidget(_pillsApp(
        state,
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false),
        activity: gate,
        runningWorkCounts: () => counts,
      ));
      await tester.pump();

      Future<void> expectKind(
        ({int bash, int workflow, int subagent}) next,
        String tooltip,
        String aria,
      ) async {
        counts = next;
        _pushSnapshot(state, const {});
        await tester.pump();
        final tooltipFinder = find.byTooltip(tooltip);
        expect(tooltipFinder, findsOneWidget);
        expect(
          find.descendant(
            of: tooltipFinder,
            matching: find.text(
              '${next.bash + next.workflow + next.subagent}',
            ),
          ),
          findsOneWidget,
        );
        expect(
          find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.label == aria,
          ),
          findsOneWidget,
        );
      }

      await expectKind(
        (bash: 1, workflow: 0, subagent: 0),
        '运行中的终端',
        '打开运行中的后台任务：Bash 1 个，工作流 0 个，子智能体 0 个，共 1 个',
      );
      await expectKind(
        (bash: 0, workflow: 3, subagent: 0),
        '打开运行中的工作流',
        '打开运行中的后台任务：Bash 0 个，工作流 3 个，子智能体 0 个，共 3 个',
      );
      await expectKind(
        (bash: 0, workflow: 0, subagent: 2),
        '打开运行中的智能体',
        '打开运行中的后台任务：Bash 0 个，工作流 0 个，子智能体 2 个，共 2 个',
      );
      await expectKind(
        (bash: 1, workflow: 1, subagent: 0),
        '打开运行中的终端与智能体',
        '打开运行中的后台任务：Bash 1 个，工作流 1 个，子智能体 0 个，共 2 个',
      );
    });

    testWidgets('four pills at 360dp hide the activity label but keep its '
        'tooltip and aria', (tester) async {
      final git = _gitController(_FakeGit(_repoHandler));
      await git.reload();
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      await tester.pumpWidget(_pillsApp(
        _stateWith({
          'goal': goal(title: '目标标题' * 10, seconds: 1186),
          'plan': {
            'items': [
              {'id': 'a', 'content': '第一步', 'status': 'completed'},
              {'id': 'b', 'content': '第二步', 'status': 'inProgress'},
              {'id': 'c', 'content': '第三步', 'status': 'pending'},
            ],
          },
        }),
        git: git,
        activity: gate,
        runningWorkCounts: () => (bash: 1, workflow: 1, subagent: 0),
      ));
      await _flush(tester);

      // A long goal title leaves no room: the three other pills drop their
      // labels and keep the icon and the number.
      expect(find.text('处理中'), findsNothing);
      expect(find.text('1 个文件已更改'), findsNothing);
      expect(find.text('活跃中'), findsNothing);
      expect(find.byIcon(ZSymbols.smart_toy), findsOneWidget);
      expect(find.text('2'), findsOneWidget);

      // Label or not, the long-press tooltip and the semantics label carry
      // the full wording.
      expect(find.byTooltip('打开运行中的终端与智能体'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Semantics &&
              w.properties.label ==
              '打开运行中的后台任务：Bash 1 个，工作流 1 个，子智能体 0 个，共 2 个',
        ),
        findsOneWidget,
      );

      final scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byType(StatusPillRow),
          matching: find.byType(Scrollable),
        ),
      );
      expect(scrollable.position.maxScrollExtent, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the activity capsule copy is real English', (tester) async {
      final gate = BackgroundActivityGate(
        window: const Duration(milliseconds: 100),
      );
      addTearDown(gate.dispose);
      await tester.pumpWidget(_pillsApp(
        _stateWith(const {}),
        git: _gitController(_FakeGit(_cleanRepoHandler)),
        settings: _ui(gitEnabled: false, locale: 'en-US'),
        activity: gate,
        runningWorkCounts: () => (bash: 0, workflow: 0, subagent: 1),
      ));
      await tester.pump();

      expect(find.text('Active'), findsOneWidget);
    });
  });
}
