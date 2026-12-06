import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/ui/chat/chat_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';

import '../../helpers/chat_role_fakes.dart';

Widget _wrap(Widget child, {String locale = 'zh-CN'}) => MaterialApp(
      theme: buildDarkTheme(),
      darkTheme: buildDarkTheme(),
      builder: (context, child) => UiSettingsProvider(
        settings: UiSettings()..locale = locale,
        child: child!,
      ),
      home: child,
    );

Map<String, dynamic> _bashWork({
  String workId = 'bash_1',
  String title = 'flutter test',
  String status = 'running',
}) =>
    {
      'workId': workId,
      'kind': 'bash',
      'title': title,
      'status': status,
      'cancellable': true,
      'startedAt': 1789279676224,
    };

Map<String, dynamic> _baseline({
  Object? at = 1000,
  List<Object?> workIds = const [],
  List<Object?> subagentIds = const [],
  List<Object?> workflowRunIds = const [],
}) => {
      'at': at,
      'workIds': workIds,
      'subagentIds': subagentIds,
      'workflowRunIds': workflowRunIds,
    };

Map<String, dynamic> _run(String runId, String status) => {
      'runId': runId,
      'status': status,
    };

Future<void> _pumpPage(
  WidgetTester tester,
  FakeChatGateway gateway, {
  List<Map<String, dynamic>>? rows,
}) async {
  await tester.pumpWidget(
    _wrap(ChatPage(
      host: gateway,
      sessionId: 's1',
      title: 't',
      turnFooterConfirmWindow: const Duration(milliseconds: 150),
    )),
  );
  gateway.feedSnapshot(
    rows ??
        [
          {'rowId': 1, 'kind': 'userInput', 'text': '开工'},
        ],
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
}

/// The activity pill is located by its aria semantics label (the visible
/// copy varies by the running/completed shape).
Future<void> _tapActivityPill(WidgetTester tester, String labelPrefix) async {
  await tester.tap(
    find.byWidgetPredicate(
      (w) =>
          w is Semantics && (w.properties.label ?? '').startsWith(labelPrefix),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// Closes the topmost sheet by its header close button.
Future<void> _closeTopSheet(WidgetTester tester) async {
  await tester.tap(find.byTooltip('关闭').last);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

int _pollCalls(FakeChatGateway gateway) =>
    gateway.calls.where((c) => c.$1 == 'backgroundBashOutput').length;

/// Unmounts the tree so every sheet-owned timer (poll + elapsed) is
/// disposed before the test zone's pending-timer check.
Future<void> _teardown(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('background bash output (R3)', () {
    testWidgets('bash rows offer live output and poll per second until done',
        (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {
          'backgroundWorks': [_bashWork()],
        };
      gateway.backgroundBashOutputResults.addAll(const [
        BackgroundBashOutput(
          kind: 'output',
          status: 'running',
          output: 'step 1',
        ),
        BackgroundBashOutput(
          kind: 'output',
          status: 'running',
          output: 'step 1\nstep 2',
        ),
        BackgroundBashOutput(
          kind: 'output',
          status: 'completed',
          output: 'step 1\nstep 2\ndone',
        ),
      ]);
      await _pumpPage(tester, gateway);
      await _tapActivityPill(tester, '打开运行中的后台任务');

      expect(find.text('查看输出'), findsOneWidget);
      await tester.tap(find.text('查看输出'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('后台命令输出'), findsOneWidget);
      expect(find.text('step 1'), findsOneWidget);
      expect(find.text('运行中，每秒刷新'), findsOneWidget);
      expect(_pollCalls(gateway), 1);
      expect(
        gateway.calls
            .where((c) => c.$1 == 'backgroundBashOutput')
            .single
            .$2,
        ['s1', 'bash_1'],
      );

      await tester.pump(const Duration(seconds: 1));
      expect(find.text('step 1\nstep 2'), findsOneWidget);
      expect(_pollCalls(gateway), 2);

      // Terminal answer: the status flips, the output stays and the timer
      // stops.
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('已结束'), findsOneWidget);
      expect(find.text('step 1\nstep 2\ndone'), findsOneWidget);
      final calls = _pollCalls(gateway);
      expect(calls, 3);

      await tester.pump(const Duration(seconds: 3));
      expect(_pollCalls(gateway), calls);

      // Closing the sheet disposes the timer; no further poll, no error.
      await _closeTopSheet(tester);
      await tester.pump(const Duration(seconds: 2));
      expect(_pollCalls(gateway), calls);
      expect(tester.takeException(), isNull);
      await _teardown(tester);
    });

    testWidgets('an unsupported answer stops polling and hides the entry',
        (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {
          'backgroundWorks': [_bashWork()],
        };
      gateway.backgroundBashOutputResults.add(
        const BackgroundBashOutput(kind: 'unsupported'),
      );
      await _pumpPage(tester, gateway);
      await _tapActivityPill(tester, '打开运行中的后台任务');

      await tester.tap(find.text('查看输出'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('当前桌面版本不支持查看后台命令输出'), findsOneWidget);
      expect(gateway.backgroundBashOutputSupported, isFalse);
      final calls = _pollCalls(gateway);
      expect(calls, 1);
      await tester.pump(const Duration(seconds: 2));
      expect(_pollCalls(gateway), calls);

      // Closing only the output sheet reveals the still-open management
      // sheet, which must already hide the entry via the conversation latch.
      await _closeTopSheet(tester);
      expect(find.text('查看输出'), findsNothing);

      // A fresh management sheet also offers no entry.
      await _closeTopSheet(tester);
      await _tapActivityPill(tester, '打开运行中的后台任务');
      expect(find.text('查看输出'), findsNothing);
      await _teardown(tester);
    });

    testWidgets('the sheet copy is real English', (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {
          'backgroundWorks': [_bashWork()],
        };
      gateway.backgroundBashOutputResults.add(
        const BackgroundBashOutput(kind: 'unsupported'),
      );
      await tester.pumpWidget(
        _wrap(
          ChatPage(host: gateway, sessionId: 's1', title: 't'),
          locale: 'en-US',
        ),
      );
      gateway.feedSnapshot([
        {'rowId': 1, 'kind': 'userInput', 'text': 'go'},
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await _tapActivityPill(tester, 'Open running background tasks');
      expect(find.text('View output'), findsOneWidget);
      await tester.tap(find.text('View output'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('Background command output'), findsOneWidget);
      expect(
        find.text(
          'This desktop version does not support viewing background '
          'command output',
        ),
        findsOneWidget,
      );
      await _teardown(tester);
    });

    testWidgets('a read exception stops polling and shows the error copy',
        (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {
          'backgroundWorks': [_bashWork()],
        };
      gateway.backgroundBashOutputResults.add(StateError('rpc boom'));
      await _pumpPage(tester, gateway);
      await _tapActivityPill(tester, '打开运行中的后台任务');

      await tester.tap(find.text('查看输出'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('无法读取后台命令输出'), findsOneWidget);
      expect(gateway.backgroundBashOutputSupported, isTrue);
      final calls = _pollCalls(gateway);
      expect(calls, 1);
      await tester.pump(const Duration(seconds: 3));
      expect(_pollCalls(gateway), calls);
      await _teardown(tester);
    });
  });

  group('activity summary count (R4)', () {
    testWidgets('completed activities show a count until the sheet opens',
        (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {'completedActivityCount': 3};
      await _pumpPage(tester, gateway);

      expect(find.text('已完成 3 项'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Semantics &&
              w.properties.label == '打开后台任务：已完成 3 项',
        ),
        findsOneWidget,
      );
      expect(find.byTooltip('打开已完成的后台任务'), findsOneWidget);

      // Opening the management sheet is the "seen it" action: the prompt
      // clears immediately, the pill itself dies with the destroy window.
      await tester.tap(find.text('已完成 3 项'));
      await tester.pump();
      expect(find.text('已完成 3 项'), findsNothing);

      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('运行中的后台任务'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('活跃中'), findsNothing);
      await _teardown(tester);
    });

    testWidgets('an activitySummaryDismissed.at change aligns the watermark',
        (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {
          'completedActivityCount': 2,
          'activitySummaryDismissed': {'at': 1000},
        };
      await _pumpPage(tester, gateway);
      // The desktop already dismissed through the current count.
      expect(find.text('已完成 2 项'), findsNothing);

      gateway.snapshotExtra = {
        'completedActivityCount': 3,
        'activitySummaryDismissed': {'at': 1000},
      };
      gateway.feedSnapshot([
        {'rowId': 2, 'kind': 'userInput', 'text': '继续'},
      ]);
      await tester.pump();
      expect(find.text('已完成 3 项'), findsOneWidget);

      // A new real user message rewrites `at`: everything up to now counts
      // as seen again.
      gateway.snapshotExtra = {
        'completedActivityCount': 3,
        'activitySummaryDismissed': {'at': 2000},
      };
      gateway.feedSnapshot([
        {'rowId': 3, 'kind': 'userInput', 'text': '新消息'},
      ]);
      await tester.pump();
      expect(find.text('已完成 3 项'), findsNothing);
      await _teardown(tester);
    });

    testWidgets('a falling count clamps, a new completion prompts again',
        (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {'completedActivityCount': 2};
      await _pumpPage(tester, gateway);
      expect(find.text('已完成 2 项'), findsOneWidget);

      // Open the sheet once (watermark = 2), then close it.
      await tester.tap(find.text('已完成 2 项'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _closeTopSheet(tester);

      // The count falls: the watermark clamps, nothing is pending.
      gateway.snapshotExtra = {'completedActivityCount': 1};
      gateway.feedSnapshot([
        {'rowId': 2, 'kind': 'userInput', 'text': '继续'},
      ]);
      await tester.pump();
      expect(find.text('已完成 1 项'), findsNothing);

      // A new completed activity beyond the watermark prompts again.
      gateway.snapshotExtra = {'completedActivityCount': 2};
      gateway.feedSnapshot([
        {'rowId': 3, 'kind': 'userInput', 'text': '再来'},
      ]);
      await tester.pump();
      expect(find.text('已完成 2 项'), findsOneWidget);
      await _teardown(tester);
    });
  });

  group('ended activity rows (activity-ended-rows)', () {
    testWidgets('§9-26 a failed terminal task outside the baseline keeps the '
        'pill, and the sheet lists it under an ended subsection',
        (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {
          'activitySummaryDismissed': _baseline(),
          'backgroundWorks': [
            _bashWork(
              workId: 'bash_1',
              title: 'flutter analyze',
              status: 'failed',
            ),
          ],
        };
      await _pumpPage(tester, gateway);

      // AC1: no running work — the failed item alone keeps the pill up.
      expect(find.text('失败 1 项'), findsOneWidget);
      expect(find.byIcon(ZSymbols.smart_toy), findsOneWidget);

      // AC7: the sheet's terminal partition carries the ended subsection.
      await _tapActivityPill(tester, '打开后台任务：失败');
      expect(find.text('终端 · 1'), findsOneWidget);
      expect(find.text('已结束'), findsOneWidget);
      expect(find.text('flutter analyze'), findsOneWidget);
      expect(find.text('失败'), findsOneWidget);

      // Closing after the sheet recorded the item seen clears the pill.
      await _closeTopSheet(tester);
      expect(find.text('失败 1 项'), findsNothing);
      expect(find.byIcon(ZSymbols.smart_toy), findsNothing);
      await _teardown(tester);
    });

    testWidgets('§9-27 a failed task inside workIds does not enter the ended '
        'subsection', (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {
          'activitySummaryDismissed': _baseline(workIds: ['bash_seen']),
          'backgroundWorks': [
            _bashWork(workId: 'bash_1', title: 'npm run build'),
            _bashWork(
              workId: 'bash_seen',
              title: 'flutter analyze',
              status: 'failed',
            ),
          ],
        };
      await _pumpPage(tester, gateway);

      // AC2: the dismissed failure contributes nothing, so the pill keeps the
      // running shape instead of the failed one.
      expect(find.text('活跃中'), findsOneWidget);
      expect(find.text('失败 1 项'), findsNothing);

      // AC8: the baseline item is not listed in the ended subsection.
      await _tapActivityPill(tester, '打开运行中的后台任务');
      expect(find.text('终端 · 1'), findsOneWidget);
      expect(find.text('已结束'), findsNothing);
      expect(find.text('flutter analyze'), findsNothing);
      await _teardown(tester);
    });

    testWidgets('§9-28 an errored run outside the baseline prompts; one inside '
        'workflowRunIds does not', (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {
          'activitySummaryDismissed':
              _baseline(workflowRunIds: ['dwfrun-seen']),
          'workflowRuns': {
            'revision': 1,
            'runs': [
              _run('dwfrun-1', 'errored'),
              _run('dwfrun-seen', 'errored'),
            ],
          },
        };
      await _pumpPage(tester, gateway);

      // AC1/AC2: one unseen failure only — the dismissed run adds nothing.
      expect(find.text('失败 1 项'), findsOneWidget);
      await _teardown(tester);
    });

    testWidgets('§9-29 a stopped run outside the baseline shows active + '
        'stopped; a new baseline at clears it', (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {
          'activitySummaryDismissed': _baseline(),
          'workflowRuns': {
            'revision': 1,
            'runs': [_run('dwfrun-1', 'stopped')],
          },
        };
      await _pumpPage(tester, gateway);

      expect(find.text('活跃'), findsOneWidget);
      expect(find.text('已停止'), findsOneWidget);

      // The desktop writes a new baseline with a real user message: it lists
      // every terminal run, so the stopped run no longer prompts.
      gateway.snapshotExtra = {
        'activitySummaryDismissed':
            _baseline(at: 2000, workflowRunIds: ['dwfrun-1']),
        'workflowRuns': {
          'revision': 1,
          'runs': [_run('dwfrun-1', 'stopped')],
        },
      };
      gateway.feedSnapshot([
        {'rowId': 2, 'kind': 'userInput', 'text': '新消息'},
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('活跃'), findsNothing);
      expect(find.text('已停止'), findsNothing);
      expect(find.byIcon(ZSymbols.smart_toy), findsNothing);
      await _teardown(tester);
    });

    testWidgets('§9-30 a failed ended subagent outside subagentIds prompts',
        (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {
          'activitySummaryDismissed': _baseline(),
          'subagents': {
            'childSessionIds': ['c1'],
            'ended': [
              {'childSessionId': 'c1', 'status': 'failed', 'endedAt': 500},
            ],
          },
        };
      await _pumpPage(tester, gateway);

      // AC1: subagents.ended is the only source of this kind.
      expect(find.text('失败 1 项'), findsOneWidget);
      await _teardown(tester);
    });

    testWidgets('§9-31 an ended subagent inside subagentIds shows no pill',
        (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {
          'activitySummaryDismissed':
              _baseline(subagentIds: ['c1'], at: 1000),
          'subagents': {
            'childSessionIds': ['c1'],
            'ended': [
              {'childSessionId': 'c1', 'status': 'failed', 'endedAt': 900},
            ],
          },
        };
      await _pumpPage(tester, gateway);

      // AC2: dismissed before the baseline at.
      expect(find.byIcon(ZSymbols.smart_toy), findsNothing);
      expect(find.text('失败 1 项'), findsNothing);
      await _teardown(tester);
    });

    testWidgets('§9-32 a running task above the ended rows: words, distinct '
        'icons and no navigation from ended rows', (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {
          'activitySummaryDismissed': _baseline(),
          'backgroundWorks': [
            _bashWork(workId: 'bash_run', title: 'npm run build'),
            _bashWork(
              workId: 'bash_fail',
              title: 'flutter analyze',
              status: 'failed',
            ),
            _bashWork(
              workId: 'bash_stop',
              title: 'sleep 900 && echo done',
              status: 'cancelled',
            ),
          ],
        };
      await _pumpPage(tester, gateway);
      await _tapActivityPill(tester, '打开运行中的后台任务');

      // AC8: running row first, ended subsection below it.
      expect(find.text('终端 · 3'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('npm run build')).dy,
        lessThan(tester.getTopLeft(find.text('已结束')).dy),
      );
      expect(
        tester.getTopLeft(find.text('已结束')).dy,
        lessThan(tester.getTopLeft(find.text('flutter analyze')).dy),
      );
      expect(
        tester.getTopLeft(find.text('flutter analyze')).dy,
        lessThan(tester.getTopLeft(find.text('sleep 900 && echo done')).dy),
      );

      // Exactly one status word each.
      expect(find.text('失败'), findsOneWidget);
      expect(find.text('已停止'), findsOneWidget);

      // Distinct status glyphs: stop only on the stopped row; the failed row
      // owns a close glyph of its own (the running row's cancel button also
      // paints one, so scope the lookup to the failed row).
      expect(find.byIcon(ZSymbols.stop), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('bg-ended-bash_fail')),
          matching: find.byIcon(ZSymbols.close),
        ),
        findsOneWidget,
      );

      // AC8: tapping an ended row opens nothing.
      await tester.tap(find.text('flutter analyze'));
      await tester.pump();
      expect(find.text('运行中的后台任务'), findsOneWidget);
      expect(find.text('已结束'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _teardown(tester);
    });

    testWidgets('§9-33 without a baseline a failed task never prompts',
        (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {
          'backgroundWorks': [
            _bashWork(
              workId: 'bash_1',
              title: 'flutter analyze',
              status: 'failed',
            ),
          ],
        };
      await _pumpPage(tester, gateway);

      // AC3: no activitySummaryDismissed — old desktops must not be flooded.
      expect(find.byIcon(ZSymbols.smart_toy), findsNothing);
      expect(find.text('失败 1 项'), findsNothing);
      await _teardown(tester);
    });

    testWidgets('§9-34 without a baseline the sheet has no ended subsection',
        (tester) async {
      final gateway = FakeChatGateway()
        ..snapshotExtra = {
          'backgroundWorks': [
            _bashWork(workId: 'bash_run', title: 'npm run build'),
            _bashWork(
              workId: 'bash_fail',
              title: 'flutter analyze',
              status: 'failed',
            ),
          ],
        };
      await _pumpPage(tester, gateway);
      await _tapActivityPill(tester, '打开运行中的后台任务');

      // AC3: one running row, no ended subsection.
      expect(find.text('终端 · 1'), findsOneWidget);
      expect(find.text('已结束'), findsNothing);
      expect(find.text('flutter analyze'), findsNothing);
      await _teardown(tester);
    });
  });
}
