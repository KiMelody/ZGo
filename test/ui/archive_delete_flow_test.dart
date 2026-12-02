import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:zgo/protocol/channel_client.dart';
import 'package:zgo/protocol/window_controller.dart'
    show ArchivalPreviewUnavailable;
import 'package:zgo/state/device_session.dart';
import 'package:zgo/state/device_store.dart';
import 'package:zgo/ui/chat/chat_page.dart';
import 'package:zgo/ui/task_list_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';

import '../helpers/fake_device_session.dart';

/// Three-phase archived delete (design 11-11): preview copy (fork count /
/// files / incomplete), blocked toasts, the in-place checking→confirm dialog,
/// the all-delete per-status aggregation, a thrown execute that never stops
/// the loop, and the two degrade fallbacks (single + batch) against a desktop
/// whose controller methods answer `Method not found:`.

/// Fake session with an observable reload: the page's `onExecuted` step
/// awaits [reloadGate] (when set), so a test can prove the result phase waits
/// for the reload and pane reset.
class _GatedReloadSession extends FakeDeviceSession {
  _GatedReloadSession({
    required super.deviceId,
    required super.params,
    super.desktopVersionOverride,
    super.entries,
    super.workspaces,
    super.relayTasks,
    super.channelHandler,
    this.reloadGate,
  });

  final Completer<void>? reloadGate;
  int reloadCalls = 0;

  @override
  Future<void> reloadTasks() async {
    reloadCalls++;
    final gate = reloadGate;
    if (gate != null) await gate.future;
  }
}

void main() {
  Future<(DeviceStore, Device)> setupDevice() async {
    SharedPreferences.setMockInitialValues({});
    final store = DeviceStore();
    await store.load();
    await store.addUrl(
        'https://zcode.z.ai/remote/v4?sid=abc&hash=xyz&t=123&mid=m1&name=songsong&app_version=3.18.0');
    return (store, store.devices.single);
  }

  Widget wrap(Widget child) => MaterialApp(
        theme: buildDarkTheme(),
        darkTheme: buildDarkTheme(),
        builder: (context, child) =>
            UiSettingsProvider(settings: UiSettings(), child: child!),
        home: child,
      );

  void usePhone(WidgetTester tester) {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
  }

  /// One archived relay row ('归档任务一' / a1) by default; opens the archive
  /// view. [extraTaskCount] appends extra archived rows (a2, a3, …) so the
  /// batch slicing / three-section cases can seed 45 tasks. [paneSessionId]
  /// seeds the right pane (only the wide layout renders it).
  Future<_GatedReloadSession> setupArchiveSession(
    WidgetTester tester, {
    String? desktopVersion = '3.18.0',
    int extraTaskCount = 0,
    Completer<void>? reloadGate,
    String? paneSessionId,
    required Future<dynamic> Function(
            String channel, String method, List<Object?> args)
        channelHandler,
  }) async {
    usePhone(tester);
    final (store, device) = await setupDevice();
    final now = DateTime.now().millisecondsSinceEpoch;
    final session = _GatedReloadSession(
      deviceId: device.id,
      params: device.params!,
      desktopVersionOverride: desktopVersion,
      reloadGate: reloadGate,
      entries: const [],
      workspaces: [
        {'workspacePath': '/repo/app', 'workspaceIdentity': 'app-id'},
      ],
      relayTasks: [
        {
          'taskId': 'a1',
          'title': '归档任务一',
          'workspacePath': '/repo/app',
          'workspaceIdentity': 'app-id',
          'displayStatus': 'idle',
          'updatedAt': now - 5,
          'archived': true,
        },
        for (var i = 2; i <= 1 + extraTaskCount; i++)
          {
            'taskId': 'a$i',
            'title': '归档任务$i',
            'workspacePath': '/repo/app',
            'workspaceIdentity': 'app-id',
            'displayStatus': 'idle',
            // Older than a1 and monotonically older with the task number, so
            // the 更新时间 order equals the seeded id order (a1, a2, a3, …).
            'updatedAt': now - 1000 - 1000 * i,
            'archived': true,
          },
      ],
      channelHandler: channelHandler,
    );
    await tester.pumpWidget(wrap(TaskListPage(
      store: store,
      hub: DeviceSessionHub(nativeListEnabled: () => false),
      device: device,
      sessionOverride: session,
      initialPaneSessionId: paneSessionId,
      initialPaneTitle: paneSessionId == null ? null : '归档任务一',
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看归档'));
    await tester.pumpAndSettle();
    return session;
  }

  /// Preview answer for a1 with a fork and two files.
  Map<String, dynamic> previewWithForks() => {
        'sessionId': 'a1',
        'revision': 'rev-a1',
        'sessionIds': ['a1', 'a1-fork'],
        'forks': [
          {'sessionId': 'a1-fork', 'title': 'fork'},
        ],
        'retainedArtifacts': <Object?>[],
        'deletedFiles': 2,
        'incomplete': false,
        'completed': true,
      };

  /// Long-press → sheet → 删除; stops right after the sheet action (the
  /// dialog's own state is what the case asserts).
  Future<void> openDeleteDialog(WidgetTester tester) async {
    await tester.longPress(find.text('归档任务一'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '删除'));
    await tester.pumpAndSettle();
  }

  group('single archived delete (3.18.0 preview → execute)', () {
    testWidgets('dialog shows while checking, then the fork count + files',
        (tester) async {
      final completer = Completer<dynamic>();
      final calls = <String>[];
      await setupArchiveSession(
        tester,
        channelHandler: (channel, method, args) async {
          calls.add(method);
          switch (method) {
            case 'previewArchivedTaskDeletion':
              return completer.future;
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.longPress(find.text('归档任务一'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, '删除'));
      await tester.pump();

      // Checking state: the delete action is disabled.
      final confirmButton =
          tester.widget<FilledButton>(find.widgetWithText(FilledButton, '删除'));
      expect(confirmButton.onPressed, isNull);

      completer.complete(previewWithForks());
      await tester.pumpAndSettle();

      // Confirmation state: official deleteItem triple (title / children /
      // files), children = sessionIds.length - 1 = 1.
      expect(
        find.textContaining('“归档任务一”：对话、1 个所属子会话'),
        findsOneWidget,
      );
      expect(find.textContaining('2 个私有附件'), findsOneWidget);
      expect(find.text('删除尚未确认完成，请重试；已删除的内容无法恢复。'), findsNothing);
      expect(calls, contains('previewArchivedTaskDeletion'));
    });

    testWidgets('confirming executes with the preview revision; the row '
        'vanishes on status=deleted', (tester) async {
      final executed = <Map<String, dynamic>>[];
      await setupArchiveSession(
        tester,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletion':
              return previewWithForks();
            case 'permanentlyDeleteArchivedTask':
              executed.add((args.single as Map).cast<String, dynamic>());
              return const {
                'sessionId': 'a1',
                'status': 'deleted',
                'sessionIds': ['a1', 'a1-fork'],
                'retainedArtifacts': 0,
              };
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await openDeleteDialog(tester);
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();

      expect(executed.single['revision'], 'rev-a1');
      expect(executed.single['operationId'], isA<String>());
      expect(find.text('归档任务一'), findsNothing);
    });

    testWidgets('a blocked preview never opens the confirmation — the '
        'official reason toast shows instead', (tester) async {
      var executed = 0;
      await setupArchiveSession(
        tester,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletion':
              return {
                ...previewWithForks(),
                'blockedReason': 'running',
                'incomplete': false,
                'completed': false,
              };
            case 'permanentlyDeleteArchivedTask':
              executed++;
              return null;
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await openDeleteDialog(tester);
      expect(
        find.text('任务仍在运行或有待处理输入，请先停止任务并处理队列。'),
        findsOneWidget,
      );
      expect(find.widgetWithText(FilledButton, '删除'), findsNothing);
      expect(executed, 0);
    });

    testWidgets('an incomplete preview adds the official retry line and '
        'still allows confirming', (tester) async {
      await setupArchiveSession(
        tester,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletion':
              return {
                ...previewWithForks(),
                'incomplete': true,
                'completed': false,
              };
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await openDeleteDialog(tester);
      expect(
        find.text('删除尚未确认完成，请重试；已删除的内容无法恢复。'),
        findsOneWidget,
      );
      final confirmButton =
          tester.widget<FilledButton>(find.widgetWithText(FilledButton, '删除'));
      expect(confirmButton.onPressed, isNotNull);
    });

    testWidgets('unknown method degrades to deleteArchivedTask (single)',
        (tester) async {
      final methods = <String>[];
      await setupArchiveSession(
        tester,
        channelHandler: (channel, method, args) async {
          methods.add(method);
          switch (method) {
            case 'previewArchivedTaskDeletion':
            case 'permanentlyDeleteArchivedTask':
              throw ChannelRpcError('Method not found: $method', null);
            case 'deleteArchivedTask':
              return const {'taskId': 'a1'};
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await openDeleteDialog(tester);
      // Legacy dialog copy (unchanged) and the 3.17.1 method.
      expect(find.text('删除这个任务？'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();

      expect(methods, contains('previewArchivedTaskDeletion'));
      expect(methods, contains('deleteArchivedTask'));
      expect(methods, isNot(contains('permanentlyDeleteArchivedTask')));
      expect(find.text('归档任务一'), findsNothing);
    });

    testWidgets('a session-data.unavailable preview refusal shows the '
        'official unavailable toast and never degrades', (tester) async {
      final methods = <String>[];
      await setupArchiveSession(
        tester,
        channelHandler: (channel, method, args) async {
          methods.add(method);
          switch (method) {
            case 'previewArchivedTaskDeletion':
              throw ChannelRpcError('session-data.unavailable', null);
            case 'deleteArchivedTask':
              return const {'taskId': 'a1'};
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await openDeleteDialog(tester);
      expect(
        find.text(
          '无法安全检查或删除：所属设备不可用、版本不支持或读取失败，请恢复后重试。',
        ),
        findsOneWidget,
      );
      // The refusal is NOT a degrade: the legacy soft-delete never runs.
      expect(methods, isNot(contains('deleteArchivedTask')));
      expect(find.text('删除这个任务？'), findsNothing);
    });
  });

  group('all archived delete (3.18.0 batch precheck → execute each)', () {
    testWidgets('per-task status aggregates into the three buckets and the '
        'batch precheck replaces per-task previews', (tester) async {
      final methods = <String>[];
      final batches = <List<Object?>>[];
      await setupArchiveSession(
        tester,
        channelHandler: (channel, method, args) async {
          methods.add(method);
          switch (method) {
            case 'previewArchivedTaskDeletions':
              batches.add((args.single as Map)['addresses'] as List<Object?>);
              return {
                'results': [
                  {'preview': previewWithForks()},
                ],
              };
            case 'previewArchivedTaskDeletion':
              throw StateError('the batch precheck must not fall back');
            case 'permanentlyDeleteArchivedTask':
              return const {
                'sessionId': 'a1',
                'status': 'deleted',
                'sessionIds': ['a1', 'a1-fork'],
                'retainedArtifacts': 0,
              };
            case 'deleteArchivedTasks':
              throw StateError('the legacy batch must not run');
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pumpAndSettle();
      // Checking → confirmation (deletable total 1).
      expect(find.text('永久删除这 1 个归档会话？'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '永久删除 1 个会话'));
      await tester.pumpAndSettle();

      expect(methods, contains('previewArchivedTaskDeletions'));
      expect(methods, isNot(contains('previewArchivedTaskDeletion')));
      expect(methods, contains('permanentlyDeleteArchivedTask'));
      expect(methods, isNot(contains('deleteArchivedTasks')));
      expect(batches.single, hasLength(1));
      expect(find.text('成功 1 项，失败 0 项，已变化跳过 0 项'), findsOneWidget);
      expect(find.text('归档任务一'), findsNothing);
    });

    testWidgets('all-blocked precheck still shows the three-section list with '
        'a disabled confirm button and no execute', (tester) async {
      var executed = 0;
      await setupArchiveSession(
        tester,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
              return {
                'results': [
                  {
                    'preview': {
                      ...previewWithForks(),
                      'blockedReason': 'in-use',
                      'completed': false,
                    },
                  },
                ],
              };
            case 'permanentlyDeleteArchivedTask':
              executed++;
              return null;
            case 'deleteArchivedTasks':
              throw StateError('the legacy batch must not run');
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pumpAndSettle();

      // Confirmation is entered (deletable 0), the blocked row carries its
      // reason and the confirm button is disabled.
      expect(find.text('永久删除这 0 个归档会话？'), findsOneWidget);
      expect(find.textContaining('另一进程正在使用此会话'), findsOneWidget);
      final confirmButton = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '永久删除 0 个会话'),
      );
      expect(confirmButton.onPressed, isNull);
      expect(executed, 0);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      // Nothing executed, the row is still listed.
      expect(find.text('归档任务一'), findsOneWidget);
    });

    testWidgets('an execute that throws is recorded as failed and the loop '
        'keeps going, then the summary replaces the toast', (tester) async {
      final methods = <String>[];
      final executed = <String>[];
      await setupArchiveSession(
        tester,
        channelHandler: (channel, method, args) async {
          methods.add(method);
          switch (method) {
            case 'previewArchivedTaskDeletions':
              return {
                'results': [
                  {'preview': previewWithForks()},
                ],
              };
            case 'permanentlyDeleteArchivedTask':
              executed.add(method);
              throw ChannelRpcError('disk busy', null);
            case 'deleteArchivedTasks':
              throw StateError('the legacy batch must not run');
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '永久删除 1 个会话'));
      await tester.pumpAndSettle();

      expect(methods, isNot(contains('deleteArchivedTasks')));
      expect(find.text('成功 0 项，失败 1 项，已变化跳过 0 项'), findsOneWidget);
      expect(
        find.text('归档任务一 — 删除尚未确认完成，请重试；已删除的内容无法恢复。'),
        findsOneWidget,
      );
      expect(executed, hasLength(1));
    });

    testWidgets('unknown method degrades the batch to deleteArchivedTasks',
        (tester) async {
      final batches = <Map<String, dynamic>>[];
      await setupArchiveSession(
        tester,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
            case 'previewArchivedTaskDeletion':
            case 'permanentlyDeleteArchivedTask':
              throw ChannelRpcError('Method not found: $method', null);
            case 'deleteArchivedTasks':
              final payload = (args.single as Map).cast<String, dynamic>();
              batches.add(payload);
              return {
                'deletedTaskIds': payload['taskIds'],
                'skippedTaskIds': const <String>[],
                'failedTaskIds': const <String>[],
              };
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pumpAndSettle();
      // Legacy confirmation copy comes back (the pre-3.18.0 dialog).
      expect(find.text('删除这 1 个归档会话？'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '全部删除'));
      await tester.pumpAndSettle();

      expect(batches, hasLength(1));
      expect(batches.single['taskIds'], ['a1']);
      expect(find.text('成功 1 项，失败 0 项，已变化跳过 0 项'), findsOneWidget);
    });
  });

  group('all archived delete dialog (11-24 four phases)', () {
    testWidgets('12 tasks precheck in 5/5/2 batches, in input order',
        (tester) async {
      final batches = <List<Object?>>[];
      final executed = <String>[];
      final gates = [
        Completer<dynamic>(),
        Completer<dynamic>(),
        Completer<dynamic>(),
      ];
      Map<String, dynamic> replyFor(List<Object?> addresses) => {
            'results': [
              for (final a in addresses)
                {
                  'preview': {
                    'sessionId': (a as Map)['taskId'],
                    'revision': 'rev-${a['taskId']}',
                    'sessionIds': [a['taskId']],
                    'deletedFiles': 0,
                    'incomplete': false,
                    'completed': true,
                  },
                },
            ],
          };
      await setupArchiveSession(
        tester,
        extraTaskCount: 11,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
              final addresses =
                  (args.single as Map)['addresses'] as List<Object?>;
              batches.add(addresses);
              return gates[batches.length - 1].future;
            case 'permanentlyDeleteArchivedTask':
              executed.add(method);
              return null;
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pump();
      expect(find.text('正在检查 0/12 个会话…'), findsOneWidget);

      gates[0].complete(replyFor(batches[0]));
      await tester.pump();
      expect(find.text('正在检查 5/12 个会话…'), findsOneWidget);

      gates[1].complete(replyFor(batches[1]));
      await tester.pump();
      expect(find.text('正在检查 10/12 个会话…'), findsOneWidget);

      gates[2].complete(replyFor(batches[2]));
      await tester.pumpAndSettle();

      expect(batches, hasLength(3));
      expect(batches[0], hasLength(5));
      expect(batches[1], hasLength(5));
      expect(batches[2], hasLength(2));
      // Every address in input order: a1 … a12 across the three batches.
      expect(
        [for (final b in batches) for (final a in b) (a as Map)['taskId']],
        [for (var i = 1; i <= 12; i++) 'a$i'],
      );
      // Nothing was deleted before the confirmation.
      expect(executed, isEmpty);
      // Deletable count in the title and the confirm label agree.
      expect(find.text('永久删除这 12 个归档会话？'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '永久删除 12 个会话'), findsOneWidget);
      // The 「将删除」lines follow the same order as the input.
      expect(
        [
          for (final line in tester.widgetList<Text>(find.descendant(
            of: find.byType(AlertDialog),
            matching: find.textContaining('：对话、0 个所属子会话'),
          )))
            line.data!.substring(1, line.data!.indexOf('”：')),
        ],
        ['归档任务一', for (var i = 2; i <= 12; i++) '归档任务$i'],
      );
    });

    testWidgets('precheck progress disables the confirm button, popping '
        'abandons the operation', (tester) async {
      final completer = Completer<dynamic>();
      final calls = <String>[];
      await setupArchiveSession(
        tester,
        channelHandler: (channel, method, args) async {
          calls.add(method);
          switch (method) {
            case 'previewArchivedTaskDeletions':
              return completer.future;
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pump();

      // Checking phase: official checking copy + description + a disabled
      // confirm label.
      expect(find.text('正在检查 0/1 个会话…'), findsOneWidget);
      expect(find.text('检查期间不会删除任何内容。可随时取消，停止后续检查。'),
          findsOneWidget);
      final checkingButton = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '正在检查…'),
      );
      expect(checkingButton.onPressed, isNull);

      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(find.text('归档任务一'), findsOneWidget);

      // The in-flight batch finishes after the pop: no execute, no extra call.
      completer.complete({
        'results': [
          {'preview': previewWithForks()},
        ],
      });
      await tester.pumpAndSettle();
      expect(calls, isNot(contains('previewArchivedTaskDeletion')));
      expect(calls, isNot(contains('permanentlyDeleteArchivedTask')));
      expect(find.text('永久删除这 1 个归档会话？'), findsNothing);
    });

    testWidgets('three-section list: deletable rows, forks and retained '
        'attachments, blocked and precheck-failed rows with reasons',
        (tester) async {
      await setupArchiveSession(
        tester,
        extraTaskCount: 2,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
              return {
                'results': [
                  {
                    'preview': {
                      'sessionId': 'a1',
                      'revision': 'rev-a1',
                      'sessionIds': ['a1', 'a1-child'],
                      'forks': [
                        {'sessionId': 'a1-fork', 'title': ''},
                        {'sessionId': 'a1-fork2', 'title': '分叉标题'},
                      ],
                      'retainedArtifacts': [
                        {
                          'sessionId': 'a1',
                          'artifactId': 'art-1',
                          'fileName': 'report.md',
                          'referrers': [
                            {'sessionId': 'a2', 'title': '引用者一'},
                            {'sessionId': 'a3', 'title': ''},
                          ],
                        },
                        {
                          'sessionId': 'a1',
                          'artifactId': 'art-2',
                          'fileName': 'orphan.bin',
                          'referrers': <Object?>[],
                        },
                      ],
                      'deletedFiles': 3,
                      'incomplete': false,
                      'completed': true,
                    },
                  },
                  {
                    'preview': {
                      'sessionId': 'a2',
                      'revision': 'rev-a2',
                      'sessionIds': ['a2'],
                      'deletedFiles': 0,
                      'incomplete': false,
                      'blockedReason': 'running',
                      'completed': false,
                    },
                  },
                  {'error': {'code': 'session-data.unavailable'}},
                ],
              };
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pumpAndSettle();

      expect(find.text('永久删除这 1 个归档会话？'), findsOneWidget);
      // 「将删除」one deleteItem line (children = 1, files = 3).
      expect(find.text('将删除'), findsOneWidget);
      expect(find.textContaining('1 个所属子会话'), findsOneWidget);
      expect(find.textContaining('3 个私有附件'), findsOneWidget);
      // 「将保留」forks (empty title falls back to the session id) and both
      // attachments (referrer titles joined, empty list falls back to the
      // official previous-reference copy).
      expect(find.text('将保留'), findsOneWidget);
      expect(find.text('独立分叉：“a1-fork”（可能含有原对话内容）'), findsOneWidget);
      expect(find.text('独立分叉：“分叉标题”（可能含有原对话内容）'), findsOneWidget);
      expect(find.text('附件 report.md：被 引用者一, a3 引用，保留文件'), findsOneWidget);
      expect(find.text('附件 orphan.bin：被 此前确认的其他会话 引用，保留文件'),
          findsOneWidget);
      expect(find.text('已发布的分享链接及分享副本保持不变，链接仍可访问。'),
          findsOneWidget);
      expect(find.textContaining('工作区文件、Git/worktree'), findsOneWidget);
      // 「本次无法删除」blocked reason and the precheck-error fallback copy.
      expect(find.text('本次无法删除'), findsOneWidget);
      expect(find.text('归档任务2 — 任务仍在运行或有待处理输入，请先停止任务并处理队列。'),
          findsOneWidget);
      expect(
        find.text('归档任务3 — 无法安全检查或删除：所属设备不可用、版本不支持或读取失败，请恢复后重试。'),
        findsOneWidget,
      );
      // Section headers use the official 18px icons; keep rows carry the
      // 16px fork / attachment glyphs (design §4.2 visual spec).
      final dialog = find.byType(AlertDialog);
      expect(
        find.descendant(of: dialog, matching: find.byIcon(ZSymbols.delete)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: dialog, matching: find.byIcon(ZSymbols.fork_right)),
        findsNWidgets(3),
      );
      expect(
        find.descendant(
            of: dialog, matching: find.byIcon(ZSymbols.warning_amber)),
        findsOneWidget,
      );
      expect(
        find.descendant(
            of: dialog, matching: find.byIcon(ZSymbols.attach_file)),
        findsNWidgets(2),
      );
    });

    testWidgets('empty sections render the official none copy', (tester) async {
      await setupArchiveSession(
        tester,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
              return {
                'results': [
                  {
                    'preview': {
                      'sessionId': 'a1',
                      'revision': 'rev-a1',
                      'sessionIds': ['a1'],
                      'forks': <Object?>[],
                      'retainedArtifacts': <Object?>[],
                      'deletedFiles': 0,
                      'incomplete': false,
                      'completed': true,
                    },
                  },
                ],
              };
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pumpAndSettle();

      // No blocked rows and no forks/attachments: 「无」 in the cannot-delete
      // section and in the dynamic part of will-keep.
      expect(find.text('无'), findsNWidgets(2));
    });

    testWidgets('every execute outcome continues: blocked counts as skipped, '
        'incomplete and thrown errors as failed, and a mid-loop throw never '
        'stops the following tasks', (tester) async {
      final executed = <String>[];
      await setupArchiveSession(
        tester,
        extraTaskCount: 3,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
              final addresses =
                  (args.single as Map)['addresses'] as List<Object?>;
              return {
                'results': [
                  for (final a in addresses)
                    {
                      'preview': {
                        'sessionId': (a as Map)['taskId'],
                        'revision': 'rev-${a['taskId']}',
                        'sessionIds': [a['taskId']],
                        'deletedFiles': 0,
                        'incomplete': false,
                        'completed': true,
                      },
                    },
                ],
              };
            case 'permanentlyDeleteArchivedTask':
              final address = (args.single as Map)['address'] as Map;
              final id = address['taskId'] as String;
              executed.add(id);
              switch (id) {
                case 'a1':
                  return {
                    'sessionId': 'a1',
                    'status': 'deleted',
                    'sessionIds': ['a1'],
                    'retainedArtifacts': 2,
                  };
                case 'a3':
                  return {
                    'sessionId': 'a3',
                    'status': 'incomplete',
                    'sessionIds': const <String>[],
                    'retainedArtifacts': 0,
                  };
                case 'a4':
                  return {
                    'sessionId': 'a4',
                    'status': 'blocked',
                    'sessionIds': const <String>[],
                    'reason': 'in-use',
                    'retainedArtifacts': 0,
                  };
              }
              // The throw lands on the SECOND row: a loop that stopped on it
              // would leave a3 and a4 unvisited.
              throw ChannelRpcError('disk busy', null);
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '永久删除 4 个会话'));
      await tester.pumpAndSettle();

      // All four ran in order: neither the throw nor the incomplete row
      // stopped the rows after them.
      expect(executed, ['a1', 'a2', 'a3', 'a4']);
      // Summary + one detail line per executed row, in execute order: the
      // thrown row and the incomplete row both take the retry copy, the
      // blocked row keeps its reason, the deleted row its kept-attachment
      // count.
      final dialog = find.byType(AlertDialog);
      expect(
        [
          for (final text
              in tester.widgetList<Text>(find.descendant(
                of: dialog,
                matching: find.byType(Text),
              )))
            text.data,
        ],
        [
          '成功 1 项，失败 2 项，已变化跳过 1 项',
          '“归档任务一”已永久删除，保留 2 个仍被引用的附件。',
          '归档任务2 — 删除尚未确认完成，请重试；已删除的内容无法恢复。',
          '归档任务3 — 删除尚未确认完成，请重试；已删除的内容无法恢复。',
          '归档任务4 — 另一进程正在使用此会话，请先关闭该会话后重试。',
          '关闭',
        ],
      );
      // Status glyphs: check for deleted, warning_amber for the throw row and
      // the incomplete row, block for the execute-blocked row (design §4.4
      // visual spec).
      expect(
        find.descendant(of: dialog, matching: find.byIcon(ZSymbols.check)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: dialog, matching: find.byIcon(ZSymbols.block)),
        findsOneWidget,
      );
      expect(
        find.descendant(
            of: dialog, matching: find.byIcon(ZSymbols.warning_amber)),
        findsNWidgets(2),
      );
    });

    testWidgets('blocked entries count as skipped in the summary and the '
        'precheck failures count as failed', (tester) async {
      final executed = <String>[];
      await setupArchiveSession(
        tester,
        extraTaskCount: 3,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
              return {
                'results': [
                  {
                    'preview': {
                      ...previewWithForks(),
                      'deletedFiles': 0,
                    },
                  },
                  {
                    'preview': {
                      'sessionId': 'a2',
                      'revision': 'rev-a2',
                      'sessionIds': ['a2'],
                      'deletedFiles': 0,
                      'blockedReason': 'in-use',
                      'incomplete': false,
                      'completed': false,
                    },
                  },
                  {'error': {'code': 'session-data.changed'}},
                  {'error': {'code': 'session-data.unavailable'}},
                ],
              };
            case 'permanentlyDeleteArchivedTask':
              executed.add(method);
              return {
                'sessionId': 'a1',
                'status': 'deleted',
                'sessionIds': ['a1', 'a1-fork'],
                'retainedArtifacts': 0,
              };
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '永久删除 1 个会话'));
      await tester.pumpAndSettle();

      // Four candidates: 1 deleted + 1 blocked (skipped) + 2 precheck errors
      // (failed) — the three numbers sum to the candidate total. The result
      // detail lists executed rows only, so the precheck rows live in the
      // summary counters alone.
      expect(find.text('成功 1 项，失败 2 项，已变化跳过 1 项'), findsOneWidget);
      expect(executed, hasLength(1));
    });

    testWidgets('the dialog cannot be closed while executing', (tester) async {
      final checkGate = Completer<dynamic>();
      final runGate = Completer<dynamic>();
      var reopened = false;
      await setupArchiveSession(
        tester,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
              // First open: hold the checking phase so the barrier tap
              // below can show what it does to a poppable dialog.
              if (!reopened) return checkGate.future;
              return {
                'results': [
                  {'preview': previewWithForks()},
                ],
              };
            case 'permanentlyDeleteArchivedTask':
              return runGate.future;
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      // Control: while checking (popping allowed) the same barrier tap
      // dismisses the dialog.
      await tester.tap(find.text('全部永久删除'));
      await tester.pump();
      await tester.pump();
      expect(find.text('正在检查 0/1 个会话…'), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(find.text('正在检查 0/1 个会话…'), findsNothing);
      checkGate.complete({
        'results': [
          {'preview': previewWithForks()},
        ],
      });
      await tester.pumpAndSettle();
      reopened = true;

      await tester.tap(find.text('全部永久删除'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '永久删除 1 个会话'));
      await tester.pump();

      // Running: actions disabled, the label says processing.
      expect(find.text('正在处理…'), findsOneWidget);
      final cancelButton =
          tester.widget<TextButton>(find.widgetWithText(TextButton, '取消'));
      expect(cancelButton.onPressed, isNull);
      final confirmButton = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '正在处理…'),
      );
      expect(confirmButton.onPressed, isNull);

      // Back never pops the dialog mid-execute.
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.text('正在处理…'), findsOneWidget);
      // Neither does tapping the barrier.
      await tester.tapAt(const Offset(10, 10));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('正在处理…'), findsOneWidget);

      runGate.complete({
        'sessionId': 'a1',
        'status': 'deleted',
        'sessionIds': ['a1', 'a1-fork'],
        'retainedArtifacts': 0,
      });
      await tester.pumpAndSettle();
      expect(find.text('成功 1 项，失败 0 项，已变化跳过 0 项'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '关闭'));
      await tester.pumpAndSettle();
      expect(find.text('成功 1 项，失败 0 项，已变化跳过 0 项'), findsNothing);
    });

    testWidgets('the precheck degrade returns to the legacy flow',
        (tester) async {
      final legacy = <Map<String, dynamic>>[];
      await setupArchiveSession(
        tester,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
            case 'previewArchivedTaskDeletion':
            case 'permanentlyDeleteArchivedTask':
              throw ChannelRpcError('Method not found: $method', null);
            case 'deleteArchivedTasks':
              final payload = (args.single as Map).cast<String, dynamic>();
              legacy.add(payload);
              return {
                'deletedTaskIds': payload['taskIds'],
                'skippedTaskIds': const <String>[],
                'failedTaskIds': const <String>[],
              };
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pumpAndSettle();
      // The batch miss falls back to the single preview, which is missing too
      // → legacy dialog.
      expect(find.text('删除这 1 个归档会话？'), findsOneWidget);
      expect(find.text('永久删除这 1 个归档会话？'), findsNothing);
      await tester.tap(find.widgetWithText(FilledButton, '全部删除'));
      await tester.pumpAndSettle();
      expect(legacy, hasLength(1));
    });

    testWidgets('a failed precheck batch stays in the new dialog and the '
        'next batch continues', (tester) async {
      final singular = <String>[];
      final legacy = <String>[];
      await setupArchiveSession(
        tester,
        extraTaskCount: 6,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
              final addresses =
                  (args.single as Map)['addresses'] as List<Object?>;
              // The first batch (5 tasks) fails as a whole: a timeout is
              // per-row data, never a degrade. The second batch answers.
              if (addresses.length == 5) {
                throw ChannelRpcError('timeout: no reply in 30000ms', null);
              }
              return {
                'results': [
                  for (final a in addresses)
                    {
                      'preview': {
                        'sessionId': (a as Map)['taskId'],
                        'revision': 'rev-${a['taskId']}',
                        'sessionIds': [a['taskId']],
                        'deletedFiles': 0,
                        'incomplete': false,
                        'completed': true,
                      },
                    },
                ],
              };
            case 'previewArchivedTaskDeletion':
              singular.add(method);
              return null;
            case 'deleteArchivedTasks':
              legacy.add(method);
              return null;
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pumpAndSettle();

      // 7 candidates: 5 precheck failures with the fallback copy, 2 still
      // deletable from the batch after the failed one.
      expect(find.text('永久删除这 2 个归档会话？'), findsOneWidget);
      expect(find.textContaining(' — 无法安全检查或删除'), findsNWidgets(5));
      expect(find.widgetWithText(FilledButton, '永久删除 2 个会话'), findsOneWidget);
      expect(find.text('删除这 7 个归档会话？'), findsNothing);
      // No per-task retry and no legacy batch.
      expect(singular, isEmpty);
      expect(legacy, isEmpty);
    });

    testWidgets('precheck batches run serially and closing mid-batch sends '
        'no further batch', (tester) async {
      final batches = <List<Object?>>[];
      final executed = <String>[];
      final secondBatch = Completer<dynamic>();
      await setupArchiveSession(
        tester,
        extraTaskCount: 44,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
              final addresses =
                  (args.single as Map)['addresses'] as List<Object?>;
              batches.add(addresses);
              if (batches.length == 2) return secondBatch.future;
              return {
                'results': [
                  for (final a in addresses)
                    {
                      'preview': {
                        'sessionId': (a as Map)['taskId'],
                        'revision': 'rev-${a['taskId']}',
                        'sessionIds': [a['taskId']],
                        'deletedFiles': 0,
                        'incomplete': false,
                        'completed': true,
                      },
                    },
                ],
              };
            case 'permanentlyDeleteArchivedTask':
              // Recorded, not fail(): the dialog's execute loop swallows a
              // handler error, so only the recorded call proves it.
              executed.add(method);
              return null;
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pump();
      await tester.pump();

      // Batch 2 is in flight; the serial loop must not start batch 3 before
      // batch 2 answers.
      expect(batches, hasLength(2));
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();

      // The in-flight batch answers after the pop: its prefix is discarded and
      // the remaining 7 batches are never requested.
      secondBatch.complete({
        'results': [
          for (var i = 6; i <= 10; i++)
            {
              'preview': {
                'sessionId': 'a$i',
                'revision': 'rev-a$i',
                'sessionIds': ['a$i'],
                'deletedFiles': 0,
                'incomplete': false,
                'completed': true,
              },
            },
        ],
      });
      await tester.pumpAndSettle();
      expect(batches, hasLength(2));
      expect(executed, isEmpty);
      expect(find.text('永久删除这 45 个归档会话？'), findsNothing);
      expect(find.text('归档任务一'), findsOneWidget);
    });

    testWidgets('onExecuted (reload) is awaited before the result phase',
        (tester) async {
      final reloadGate = Completer<void>();
      final session = await setupArchiveSession(
        tester,
        reloadGate: reloadGate,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
              return {
                'results': [
                  {'preview': previewWithForks()},
                ],
              };
            case 'permanentlyDeleteArchivedTask':
              return {
                'sessionId': 'a1',
                'status': 'deleted',
                'sessionIds': ['a1', 'a1-fork'],
                'retainedArtifacts': 0,
              };
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '永久删除 1 个会话'));
      // Not pumpAndSettle: the gated reload keeps the page's indeterminate
      // reload bar animating until the gate opens.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // The execute loop finished and onExecuted's reload is in flight: the
      // dialog stays in the running phase, no summary yet.
      expect(session.reloadCalls, 1);
      expect(find.text('正在处理…'), findsOneWidget);
      expect(find.text('成功 1 项，失败 0 项，已变化跳过 0 项'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);

      reloadGate.complete();
      await tester.pumpAndSettle();
      expect(find.text('成功 1 项，失败 0 项，已变化跳过 0 项'), findsOneWidget);
      expect(find.text('正在处理…'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.tap(find.widgetWithText(TextButton, '关闭'));
      await tester.pumpAndSettle();
    });

    testWidgets(
        'onExecuted clears the right pane when it shows a deleted task',
        (tester) async {
      await setupArchiveSession(
        tester,
        paneSessionId: 'a1',
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
              return {
                'results': [
                  {
                    'preview': {
                      'sessionId': 'a1',
                      'revision': 'rev-a1',
                      'sessionIds': ['a1'],
                      'deletedFiles': 0,
                      'incomplete': false,
                      'completed': true,
                    },
                  },
                ],
              };
            case 'permanentlyDeleteArchivedTask':
              return {
                'sessionId': 'a1',
                'status': 'deleted',
                'sessionIds': ['a1'],
                'retainedArtifacts': 0,
              };
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '永久删除 1 个会话'));
      await tester.pumpAndSettle();
      expect(find.text('成功 1 项，失败 0 项，已变化跳过 0 项'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '关闭'));
      await tester.pumpAndSettle();

      // Widen into the dual-pane layout to observe the right pane directly.
      tester.view.physicalSize = const Size(1200, 900);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(ChatPage), findsNothing);
      expect(find.text('选择左侧任务查看会话'), findsOneWidget);
    });

    testWidgets('confirm and result phases match the visual spec (4.2 / 4.4)',
        (tester) async {
      await setupArchiveSession(
        tester,
        extraTaskCount: 2,
        channelHandler: (channel, method, args) async {
          switch (method) {
            case 'previewArchivedTaskDeletions':
              final addresses =
                  (args.single as Map)['addresses'] as List<Object?>;
              return {
                'results': [
                  for (final raw in addresses)
                    () {
                      final id = (raw as Map)['taskId'] as String;
                      if (id == 'a1') {
                        return {
                          'preview': {
                            'sessionId': 'a1',
                            'revision': 'rev-a1',
                            'sessionIds': ['a1', 'a1-child'],
                            'forks': [
                              {'sessionId': 'fk', 'title': '分叉'},
                            ],
                            'retainedArtifacts': [
                              {
                                'sessionId': 'a1',
                                'artifactId': 'art-1',
                                'fileName': 'a.md',
                                'referrers': [
                                  {'sessionId': 'r1', 'title': '引用者'},
                                ],
                              },
                            ],
                            'deletedFiles': 3,
                            'incomplete': false,
                            'completed': true,
                          },
                        };
                      }
                      return {
                        'preview': {
                          'sessionId': id,
                          'revision': 'rev-$id',
                          'sessionIds': [id],
                          'deletedFiles': 0,
                          'incomplete': false,
                          'completed': true,
                        },
                      };
                    }(),
                ],
              };
            case 'permanentlyDeleteArchivedTask':
              final address = (args.single as Map)['address'] as Map;
              final id = address['taskId'] as String;
              if (id == 'a2') {
                return {
                  'sessionId': 'a2',
                  'status': 'blocked',
                  'reason': 'in-use',
                };
              }
              if (id == 'a3') {
                return {'sessionId': 'a3', 'status': 'incomplete'};
              }
              return {
                'sessionId': 'a1',
                'status': 'deleted',
                'sessionIds': ['a1', 'a1-child'],
                'retainedArtifacts': 1,
              };
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      await tester.tap(find.text('全部永久删除'));
      await tester.pumpAndSettle();
      final ctx = tester.element(find.byType(AlertDialog));
      final soft = ZInk.soft(ctx);
      final neutral = ZInk.iconNeutral(ctx);
      final solid = ZInk.solid(ctx);
      final muted = ZInk.muted(ctx);

      final scrollColumn = tester.widget<Column>(
        find
            .descendant(
              of: find.byType(SingleChildScrollView),
              matching: find.byType(Column),
            )
            .first,
      );
      expect(scrollColumn.children.length, 8);
      final desc = scrollColumn.children[0] as Text;
      expect(desc.style!.fontSize, 14);
      expect(desc.style!.color, soft);
      expect((scrollColumn.children[1] as SizedBox).height, 18);
      expect((scrollColumn.children[3] as SizedBox).height, 18);
      expect((scrollColumn.children[5] as SizedBox).height, 18);
      expect((scrollColumn.children[7] as SizedBox).height, 4);

      for (final label in ['将删除', '将保留', '本次无法删除']) {
        final row = find
            .ancestor(of: find.text(label), matching: find.byType(Row))
            .first;
        final children = tester.widget<Row>(row).children;
        expect(children.length, 3);
        final icon = tester.widget<Icon>(
          find.descendant(of: row, matching: find.byType(Icon)),
        );
        expect(icon.size, 18);
        expect(icon.color, neutral);
        expect((children[1] as SizedBox).width, 8);
        final text = tester.widget<Text>(
          find.descendant(of: row, matching: find.byType(Text)),
        );
        expect(text.style!.fontSize, 16);
        expect(text.style!.fontWeight, FontWeight.w600);
        final section = tester.widget<Column>(
          find.ancestor(of: row, matching: find.byType(Column)).first,
        );
        expect((section.children[1] as SizedBox).height, 8);
      }

      final deleteLine = find.textContaining('：对话、1 个所属子会话');
      var pad = tester
          .widget<Padding>(
            find.ancestor(of: deleteLine, matching: find.byType(Padding)).first,
          )
          .padding as EdgeInsets;
      expect(pad, const EdgeInsets.fromLTRB(4, 8, 4, 8));
      expect(tester.widget<Text>(deleteLine).style!.fontSize, 14);
      expect(tester.widget<Text>(deleteLine).style!.color, solid);

      for (final line in [
        '独立分叉：“分叉”（可能含有原对话内容）',
        '附件 a.md：被 引用者 引用，保留文件',
      ]) {
        final text = find.text(line);
        pad = tester
            .widget<Padding>(
              find.ancestor(of: text, matching: find.byType(Padding)).first,
            )
            .padding as EdgeInsets;
        expect(pad, const EdgeInsets.fromLTRB(4, 8, 4, 8));
        final row =
            find.ancestor(of: text, matching: find.byType(Row)).first;
        final icon = tester.widget<Icon>(
          find.descendant(of: row, matching: find.byType(Icon)),
        );
        expect(icon.size, 16);
        expect((tester.widget<Row>(row).children[1] as SizedBox).width, 8);
        final style = tester.widget<Text>(text).style!;
        expect(style.fontSize, 14);
        expect(icon.color, style.color);
      }

      for (final note in [
        '已发布的分享链接及分享副本保持不变，链接仍可访问。',
        '工作区文件、Git/worktree、目录级记忆与检查点、导出副本、备份和应用日志不在删除范围内。',
      ]) {
        final text = find.text(note);
        pad = tester
            .widget<Padding>(
              find.ancestor(of: text, matching: find.byType(Padding)).first,
            )
            .padding as EdgeInsets;
        expect(pad, const EdgeInsets.fromLTRB(28, 8, 4, 8));
        expect(tester.widget<Text>(text).style!.fontSize, 14);
        expect(tester.widget<Text>(text).style!.color, soft);
      }

      final none = find.text('无');
      expect(none, findsOneWidget);
      pad = tester
          .widget<Padding>(
            find.ancestor(of: none, matching: find.byType(Padding)).first,
          )
          .padding as EdgeInsets;
      expect(pad, const EdgeInsets.all(4));
      final noneStyle = tester.widget<Text>(none).style!;
      expect(noneStyle.fontSize, 13);
      expect(noneStyle.color, muted);

      await tester.tap(find.widgetWithText(FilledButton, '永久删除 3 个会话'));
      await tester.pumpAndSettle();

      expect(
        tester.widget<AlertDialog>(find.byType(AlertDialog)).title,
        isNull,
      );
      final rctx = tester.element(find.byType(AlertDialog));
      final summary = find.text('成功 1 项，失败 1 项，已变化跳过 1 项');
      pad = tester
          .widget<Padding>(
            find.ancestor(of: summary, matching: find.byType(Padding)).first,
          )
          .padding as EdgeInsets;
      expect(pad, const EdgeInsets.fromLTRB(4, 8, 4, 14));
      final sumStyle = tester.widget<Text>(summary).style!;
      expect(sumStyle.fontSize, 15);
      expect(sumStyle.fontWeight, FontWeight.w600);

      for (final (line, glyph, iconColor, textColor) in [
        (
          '“归档任务一”已永久删除，保留 1 个仍被引用的附件。',
          ZSymbols.check,
          ZInk.successTone(rctx),
          ZInk.solid(rctx),
        ),
        (
          '归档任务2 — 另一进程正在使用此会话，请先关闭该会话后重试。',
          ZSymbols.block,
          ZInk.muted(rctx),
          ZInk.soft(rctx),
        ),
        (
          '归档任务3 — 删除尚未确认完成，请重试；已删除的内容无法恢复。',
          ZSymbols.warning_amber,
          ZInk.warningTone(rctx),
          ZInk.solid(rctx),
        ),
      ]) {
        final text = find.text(line);
        pad = tester
            .widget<Padding>(
              find.ancestor(of: text, matching: find.byType(Padding)).first,
            )
            .padding as EdgeInsets;
        expect(pad, const EdgeInsets.symmetric(horizontal: 4, vertical: 8));
        final row =
            find.ancestor(of: text, matching: find.byType(Row)).first;
        final icon = tester.widget<Icon>(
          find.descendant(of: row, matching: find.byType(Icon)),
        );
        expect(icon.icon, glyph);
        expect(icon.size, 16);
        expect(icon.color, iconColor);
        expect((tester.widget<Row>(row).children[1] as SizedBox).width, 8);
        final style = tester.widget<Text>(text).style!;
        expect(style.fontSize, 14);
        expect(style.color, textColor);
      }
    });
  });

  group('archive delete capability routing (11-24 §5.3)', () {
    /// 3.17.1 has `archivedDelete` but not `archivedPermanentDelete`: the
    /// entry goes straight to the legacy confirmation, never opening the
    /// four-phase dialog (no precheck RPC at all).
    testWidgets('3.17.1 taps bypass the new dialog entirely', (tester) async {
      final methods = <String>[];
      final batches = <Map<String, dynamic>>[];
      await setupArchiveSession(
        tester,
        desktopVersion: '3.17.1',
        channelHandler: (channel, method, args) async {
          methods.add(method);
          switch (method) {
            case 'deleteArchivedTasks':
              batches.add((args.single as Map).cast<String, dynamic>());
              return {
                'deletedTaskIds': (args.single as Map)['taskIds'],
                'skippedTaskIds': const <String>[],
                'failedTaskIds': const <String>[],
              };
            case 'previewArchivedTaskDeletions':
            case 'previewArchivedTaskDeletion':
            case 'permanentlyDeleteArchivedTask':
              throw StateError('no permanent-delete call on 3.17.1');
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );

      // Legacy copy, not 全部永久删除.
      expect(find.text('全部删除'), findsOneWidget);
      expect(find.text('全部永久删除'), findsNothing);

      await tester.tap(find.text('全部删除'));
      await tester.pumpAndSettle();
      expect(find.text('删除这 1 个归档会话？'), findsOneWidget);
      expect(find.text('永久删除这 1 个归档会话？'), findsNothing);
      expect(methods, isNot(contains('previewArchivedTaskDeletions')));

      await tester.tap(find.widgetWithText(FilledButton, '全部删除'));
      await tester.pumpAndSettle();
      expect(batches, hasLength(1));
      expect(batches.single['taskIds'], ['a1']);
    });

    /// A session that already degraded (window controller pinned unavailable)
    /// reads as the legacy path even on 3.18.0 — the entry routes straight to
    /// the legacy flow without a precheck round trip.
    testWidgets('a degraded 3.18.0 session routes straight to the legacy flow',
        (tester) async {
      final methods = <String>[];
      final batches = <Map<String, dynamic>>[];
      final session = await setupArchiveSession(
        tester,
        desktopVersion: '3.18.0',
        channelHandler: (channel, method, args) async {
          methods.add(method);
          switch (method) {
            case 'deleteArchivedTasks':
              batches.add((args.single as Map).cast<String, dynamic>());
              return {
                'deletedTaskIds': (args.single as Map)['taskIds'],
                'skippedTaskIds': const <String>[],
                'failedTaskIds': const <String>[],
              };
            case 'previewArchivedTaskDeletions':
            case 'previewArchivedTaskDeletion':
            case 'permanentlyDeleteArchivedTask':
              throw ChannelRpcError('Method not found: $method', null);
            case 'listTaskList':
              return const {
                'items': <dynamic>[],
                'total': 0,
                'hasMore': false,
              };
            case 'listPinnedTaskIds':
            case 'listArchivedTasks':
              return const <dynamic>[];
          }
          return null;
        },
      );
      // Degrade the link the way a failed single precheck does (the batch
      // miss alone must never flip this flag — design §2.2).
      try {
        await session.previewArchiveDeletion('a1');
      } on ArchivalPreviewUnavailable {
        // Expected: the unknown-method reply pins the pair unavailable.
      }
      expect(session.windowControllerAvailable, isFalse);

      // Re-render the archive view: a page rebuild picks up the degraded
      // verdict, so the entry switches to the legacy copy and route.
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('退出归档视图'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('查看归档'));
      await tester.pumpAndSettle();

      // The entry now reads as the legacy path.
      expect(find.text('全部删除'), findsOneWidget);
      expect(find.text('全部永久删除'), findsNothing);
      await tester.tap(find.text('全部删除'));
      await tester.pumpAndSettle();
      expect(find.text('删除这 1 个归档会话？'), findsOneWidget);
      expect(methods, isNot(contains('previewArchivedTaskDeletions')));
      await tester.tap(find.widgetWithText(FilledButton, '全部删除'));
      await tester.pumpAndSettle();
      expect(batches, hasLength(1));
    });

    /// When a 3.18.0 session degrades during precheck and the user cancels the
    /// fallback legacy confirmation, the archive view immediately reflects the
    /// degraded state without leaving and re-entering the view.
    testWidgets(
      'precheck degrade refreshes the entry to legacy copy immediately even '
      'when the legacy dialog is cancelled',
      (tester) async {
        final methods = <String>[];
        final session = await setupArchiveSession(
          tester,
          desktopVersion: '3.18.0',
          channelHandler: (channel, method, args) async {
            methods.add(method);
            switch (method) {
              case 'previewArchivedTaskDeletions':
              case 'previewArchivedTaskDeletion':
              case 'permanentlyDeleteArchivedTask':
                throw ChannelRpcError('Method not found: $method', null);
              case 'listTaskList':
                return const {
                  'items': <dynamic>[],
                  'total': 0,
                  'hasMore': false,
                };
              case 'listPinnedTaskIds':
              case 'listArchivedTasks':
                return const <dynamic>[];
            }
            return null;
          },
        );

        expect(find.text('全部永久删除'), findsOneWidget);
        await tester.tap(find.text('全部永久删除'));
        await tester.pumpAndSettle();
        // Fell back to the legacy confirmation dialog.
        expect(find.text('删除这 1 个归档会话？'), findsOneWidget);
        await tester.tap(find.widgetWithText(TextButton, '取消'));
        await tester.pumpAndSettle();

        expect(session.windowControllerAvailable, isFalse);
        expect(find.text('全部删除'), findsOneWidget);
        expect(find.text('全部永久删除'), findsNothing);

        // Next tap routes directly to legacy without issuing another precheck.
        methods.clear();
        await tester.tap(find.text('全部删除'));
        await tester.pumpAndSettle();
        expect(find.text('删除这 1 个归档会话？'), findsOneWidget);
        expect(methods, isNot(contains('previewArchivedTaskDeletions')));
        expect(methods, isNot(contains('previewArchivedTaskDeletion')));
      },
    );
  });
}