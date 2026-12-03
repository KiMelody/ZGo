import 'dart:async';

import 'package:flutter/material.dart';

import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/ui/chat/goal_panel.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';

ConversationState _stateWith(Map<String, dynamic> snapshot) {
  final state = ConversationState();
  state.applyFrame({
    'toSeq': 1,
    'payload': {
      'kind': 'snapshot',
      'snapshot': {
        'sessionId': 's1',
        'logEpoch': 'e1',
        'revision': 1,
        ...snapshot,
      },
    },
  }, onGap: () {});
  return state;
}

Widget _wrap(ConversationState state, {String locale = 'zh-CN'}) => MaterialApp(
      // The provider must wrap the navigator so modal sheets inherit the
      // locale too (sheets mount in the app overlay, not under `home`).
      builder: (context, child) => UiSettingsProvider(
        settings: UiSettings()..locale = locale,
        child: child!,
      ),
      home: Scaffold(
        body: GoalPanel(
          state: state,
          onPauseGoal: (_) async {},
          onResumeGoal: (_) async {},
        ),
      ),
    );

void main() {
  final goal = {
    'summaryTitle': 'Commit 后按方案逐步执行并验证',
    'objective': '没问题 先 commit 然后上面的方案 step by step 的做',
    'timeUsedSeconds': 1186,
    'status': 'active',
    'iterations': [
      {
        'iteration': 1,
        'items': [
          {'id': 'a', 'content': 'commit 当前基线', 'status': 'completed'},
          {'id': 'b', 'content': '批 D：符号改名', 'status': 'inProgress'},
          {'id': 'c', 'content': '批 E：类型化', 'status': 'pending'},
        ],
      },
    ],
  };

  testWidgets('renders goal title, progress and pending items', (tester) async {
    final state = _stateWith({
      'goal': goal,
      'subagents': {
        'running': [
          {
            'title': '类型化三个 main chunk 文件',
            'status': 'running',
            'startedAt': DateTime.now().millisecondsSinceEpoch - 60000,
          },
        ],
      },
    });
    await tester.pumpWidget(_wrap(state));
    await tester.pump();

    expect(find.text('目标'), findsOneWidget);
    // Duration copy comes from the tables (chat.time.secOnly / minSec).
    expect(find.text('19 分 46 秒'), findsOneWidget);
    expect(find.text('Commit 后按方案逐步执行并验证'), findsOneWidget);
    expect(find.text('1/3'), findsOneWidget); // 1 completed of 3
    // completed items are collapsed: only inProgress + pending visible
    expect(find.text('批 D：符号改名'), findsOneWidget);
    expect(find.text('批 E：类型化'), findsOneWidget);
    expect(find.text('commit 当前基线'), findsNothing);
    // running subagent with elapsed time
    expect(find.text('类型化三个 main chunk 文件'), findsOneWidget);
    expect(find.textContaining('已运行 1 分'), findsOneWidget);
  });

  testWidgets('en locale renders English durations', (tester) async {
    final state = _stateWith({
      'goal': goal,
      'subagents': {
        'running': [
          {
            'title': 'Type the three main chunk files',
            'status': 'running',
            'startedAt': DateTime.now().millisecondsSinceEpoch - 60000,
          },
        ],
      },
    });
    await tester.pumpWidget(_wrap(state, locale: 'en-US'));
    await tester.pump();

    expect(find.text('Goal'), findsOneWidget);
    expect(find.text('19m 46s'), findsOneWidget);
    expect(find.textContaining('Ran for 1m'), findsOneWidget);
  });

  testWidgets('expanding shows completed items', (tester) async {
    final state = _stateWith({'goal': goal});
    await tester.pumpWidget(_wrap(state));
    await tester.pump();

    await tester.tap(find.textContaining('已完成 1 项'));
    await tester.pump();

    expect(find.text('commit 当前基线'), findsOneWidget);
  });

  testWidgets('no goal renders nothing', (tester) async {
    final state = _stateWith({});
    await tester.pumpWidget(_wrap(state));
    await tester.pump();
    expect(find.text('目标'), findsNothing);
  });

  testWidgets('the original objective shows under the short title', (tester) async {
    final state = _stateWith({'goal': goal});
    await tester.pumpWidget(_wrap(state));
    await tester.pump();

    expect(find.text('Commit 后按方案逐步执行并验证'), findsOneWidget);
    expect(find.text('没问题 先 commit 然后上面的方案 step by step 的做'),
        findsOneWidget);
    // The block is a tile-filled, field-radius surface across the panel.
    final block = tester.widget<Container>(find.ancestor(
      of: find.text('没问题 先 commit 然后上面的方案 step by step 的做'),
      matching: find.byType(Container),
    ).first);
    final decor = block.decoration! as BoxDecoration;
    expect(
      decor.color,
      ZInk.tile(tester.element(find.byType(GoalPanel))),
    );
    expect(decor.borderRadius, BorderRadius.circular(ZRadius.field));
    expect(block.padding,
        const EdgeInsets.symmetric(vertical: 8, horizontal: 12));
    expect(block.margin, const EdgeInsets.only(top: 8));
    // The block spans the panel's width (design: 铺满面板宽度).
    final blockFinder = find.ancestor(
      of: find.text('没问题 先 commit 然后上面的方案 step by step 的做'),
      matching: find.byType(Container),
    ).first;
    expect(
      tester.getSize(blockFinder).width,
      tester.getSize(find.byType(GoalPanel)).width,
    );
  });

  testWidgets('objective equal to the title renders once, without the block',
      (tester) async {
    final state = _stateWith({
      'goal': {
        ...goal,
        'summaryTitle': '先 commit 再逐步验证',
        'objective': '先 commit 再逐步验证',
      },
    });
    await tester.pumpWidget(_wrap(state));
    await tester.pump();

    expect(find.text('先 commit 再逐步验证'), findsOneWidget);
    // No second copy and no tile block anywhere in the panel.
    expect(find.textContaining('先 commit 再逐步验证'), findsOneWidget);
    final blocks = find.descendant(
      of: find.byType(GoalPanel),
      matching: find.byWidgetPredicate((widget) =>
          widget is Container &&
          widget.decoration is BoxDecoration &&
          (widget.decoration! as BoxDecoration).color ==
              ZInk.tile(tester.element(find.byType(GoalPanel))) &&
          (widget.decoration! as BoxDecoration).borderRadius ==
              BorderRadius.circular(ZRadius.field)),
    );
    expect(blocks, findsNothing,
        reason: 'the objective block must not appear');
  });

  group('availability gating (11-24 R3)', () {
    /// The header pause/resume control is the only icon-sized InkWell in
    /// the goal banner; disabled means it carries no tap handler.
    InkWell pauseControl(WidgetTester tester, IconData icon) =>
        tester.widget<InkWell>(
          find.ancestor(
            of: find.byIcon(icon),
            matching: find.byType(InkWell),
          ).first,
        );

    testWidgets('pauseGoal.allowed=false drops the pause tap', (tester) async {
      final state = _stateWith({
        'goal': goal,
        'availability': {
          'pauseGoal': {'allowed': false, 'reasonCode': 'runtime.busy'},
        },
      });
      await tester.pumpWidget(_wrap(state));
      await tester.pump();

      expect(pauseControl(tester, ZSymbols.pause).onTap, isNull);
    });

    testWidgets('pauseGoal defaults to allowed when availability is absent',
        (tester) async {
      final state = _stateWith({'goal': goal});
      await tester.pumpWidget(_wrap(state));
      await tester.pump();

      expect(pauseControl(tester, ZSymbols.pause).onTap, isNotNull);
    });

    testWidgets('resumeGoal.allowed=false drops the resume tap',
        (tester) async {
      final state = _stateWith({
        'goal': {...goal, 'status': 'paused'},
        'availability': {
          'resumeGoal': {'allowed': false, 'reasonCode': 'runtime.busy'},
        },
      });
      await tester.pumpWidget(_wrap(state));
      await tester.pump();

      expect(pauseControl(tester, ZSymbols.play_arrow).onTap, isNull);
    });

    testWidgets('a state.updated flip greys the pause control next frame',
        (tester) async {
      final state = _stateWith({'goal': goal});
      await tester.pumpWidget(_wrap(state));
      await tester.pump();
      expect(pauseControl(tester, ZSymbols.pause).onTap, isNotNull);

      state.applyFrame({
        'toSeq': 2,
        'payload': {
          'kind': 'deltas',
          'deltas': [
            {
              'op': 'state.updated',
              'patch': {
                'availability': {
                  'pauseGoal': {'allowed': false},
                },
              },
            },
          ],
        },
      }, onGap: () {});
      await tester.pump();

      expect(pauseControl(tester, ZSymbols.pause).onTap, isNull);
    });
  });

  group('showPlanStepsSheet', () {
    testWidgets('renders all three step states with the official icons',
        (tester) async {
      final state = _stateWith({
        'plan': {
          'items': [
            {'id': 'a', 'content': '第一步', 'status': 'completed'},
            {'id': 'b', 'content': '第二步', 'status': 'inProgress'},
            {'id': 'c', 'content': '第三步', 'status': 'pending'},
          ],
        },
      });
      await tester.pumpWidget(_wrap(state));
      await tester.pump();
      unawaited(showPlanStepsSheet(tester.element(find.byType(GoalPanel)),
          state: state));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('处理中'), findsOneWidget);
      expect(find.text('1/3'), findsOneWidget);
      expect(find.text('第一步'), findsOneWidget);
      expect(find.text('第二步'), findsOneWidget);
      expect(find.text('第三步'), findsOneWidget);
      expect(find.byIcon(ZSymbols.check_circle), findsOneWidget);
      // In progress is the right arrow (GoalPanel's old spinner is gone).
      expect(find.byIcon(ZSymbols.chevron_right), findsOneWidget);
      expect(find.byIcon(ZSymbols.circle), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      final completedText = tester.widget<Text>(find.text('第一步'));
      expect(completedText.style!.decoration, TextDecoration.lineThrough);
      final runningText = tester.widget<Text>(find.text('第二步'));
      expect(runningText.style!.decoration, TextDecoration.none);
    });

    testWidgets('all-completed plan titles the sheet 已完成', (tester) async {
      final state = _stateWith({
        'plan': {
          'items': [
            {'id': 'a', 'content': '第一步', 'status': 'completed'},
            {'id': 'b', 'content': '第二步', 'status': 'completed'},
          ],
        },
      });
      await tester.pumpWidget(_wrap(state));
      await tester.pump();
      unawaited(showPlanStepsSheet(tester.element(find.byType(GoalPanel)),
          state: state));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('已完成'), findsOneWidget);
      expect(find.text('2/2'), findsOneWidget);
      expect(find.byIcon(ZSymbols.chevron_right), findsNothing);
      expect(find.byIcon(ZSymbols.circle), findsNothing);
    });

    testWidgets('all-pending plan titles the sheet 待处理', (tester) async {
      final state = _stateWith({
        'plan': {
          'items': [
            {'id': 'a', 'content': '第一步', 'status': 'pending'},
          ],
        },
      });
      await tester.pumpWidget(_wrap(state));
      await tester.pump();
      unawaited(showPlanStepsSheet(tester.element(find.byType(GoalPanel)),
          state: state));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('待处理'), findsOneWidget);
      expect(find.text('0/1'), findsOneWidget);
    });

    testWidgets('reveals the first in-progress step after the first frame',
        (tester) async {
      // A list far taller than the sheet's 85% height cap, with the only
      // in-progress step at the very bottom.
      final state = _stateWith({
        'plan': {
          'items': [
            for (var i = 0; i < 40; i++)
              {
                'id': 'p$i',
                'content': '待处理步骤 $i',
                'status': 'pending',
              },
            {'id': 'run', 'content': '进行中的步骤', 'status': 'inProgress'},
          ],
        },
      });
      await tester.pumpWidget(_wrap(state));
      await tester.pump();
      unawaited(showPlanStepsSheet(tester.element(find.byType(GoalPanel)),
          state: state));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final scrollable = tester.state<ScrollableState>(find.descendant(
        of: find.byType(BottomSheet),
        matching: find.byType(Scrollable),
      ).first);
      expect(scrollable.position.pixels, greaterThan(0),
          reason: 'the sheet scrolled to the running step');
      expect(find.text('进行中的步骤'), findsOneWidget);
    });

    testWidgets('does not scroll when a step turns in-progress after opening',
        (tester) async {
      // Same tall list, but nothing running when the sheet opens: the one
      // reveal has already happened, so a later in-progress step leaves the
      // offset at 0 (design §6 / check C-07).
      final state = _stateWith({
        'plan': {
          'items': [
            for (var i = 0; i < 40; i++)
              {
                'id': 'p$i',
                'content': '待处理步骤 $i',
                'status': 'pending',
              },
          ],
        },
      });
      await tester.pumpWidget(_wrap(state));
      await tester.pump();
      unawaited(showPlanStepsSheet(tester.element(find.byType(GoalPanel)),
          state: state));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final scrollable = tester.state<ScrollableState>(find.descendant(
        of: find.byType(BottomSheet),
        matching: find.byType(Scrollable),
      ).first);
      expect(scrollable.position.pixels, 0);

      state.applyFrame({
        'toSeq': 2,
        'payload': {
          'kind': 'snapshot',
          'snapshot': {
            'sessionId': 's1',
            'logEpoch': 'e1',
            'revision': 2,
            'plan': {
              'items': [
                for (var i = 0; i < 40; i++)
                  {
                    'id': 'p$i',
                    'content': '待处理步骤 $i',
                    'status': i == 35 ? 'inProgress' : 'pending',
                  },
              ],
            },
          },
        },
      }, onGap: () {});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(scrollable.position.pixels, 0,
          reason: 'the reveal fires once, on the first frame only');
      expect(find.text('待处理步骤 35'), findsOneWidget);
    });

    testWidgets('en locale locks the 处理中 title copy', (tester) async {
      final state = _stateWith({
        'plan': {
          'items': [
            {'id': 'a', 'content': '第一步', 'status': 'completed'},
            {'id': 'b', 'content': '第二步', 'status': 'inProgress'},
            {'id': 'c', 'content': '第三步', 'status': 'pending'},
          ],
        },
      });
      await tester.pumpWidget(_wrap(state, locale: 'en-US'));
      await tester.pump();
      unawaited(showPlanStepsSheet(tester.element(find.byType(GoalPanel)),
          state: state));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('In progress'), findsOneWidget);
    });

    testWidgets('en locale locks the 已完成 title copy', (tester) async {
      final state = _stateWith({
        'plan': {
          'items': [
            {'id': 'a', 'content': '第一步', 'status': 'completed'},
          ],
        },
      });
      await tester.pumpWidget(_wrap(state, locale: 'en-US'));
      await tester.pump();
      unawaited(showPlanStepsSheet(tester.element(find.byType(GoalPanel)),
          state: state));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('Completed'), findsOneWidget);
    });

    testWidgets('en locale locks the 待处理 title copy', (tester) async {
      final state = _stateWith({
        'plan': {
          'items': [
            {'id': 'a', 'content': '第一步', 'status': 'pending'},
          ],
        },
      });
      await tester.pumpWidget(_wrap(state, locale: 'en-US'));
      await tester.pump();
      unawaited(showPlanStepsSheet(tester.element(find.byType(GoalPanel)),
          state: state));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('Pending'), findsOneWidget);
    });
  });
}
