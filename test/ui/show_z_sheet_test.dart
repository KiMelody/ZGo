import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/ui/widgets/sheet_scaffold.dart';

/// Hosts an [open] callback behind a button so tests can push a sheet from a
/// real page context.
Widget _host(void Function(BuildContext context) open) => MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => open(context),
            child: const Text('open'),
          ),
        ),
      ),
    );

Future<void> _open(
  WidgetTester tester,
  void Function(BuildContext context) open,
) async {
  await tester.pumpWidget(_host(open));
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

const Key _contentKey = Key('sheet-content');

Future<({Rect content, Rect sheet})> _measureSheet(
  WidgetTester tester, {
  required bool frameworkHandle,
  required bool isScrollControlled,
  required WidgetBuilder builder,
}) async {
  await tester.pumpWidget(_host((context) {
    if (frameworkHandle) {
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: isScrollControlled,
        showDragHandle: true,
        builder: builder,
      );
    } else {
      showZSheet<void>(
        context,
        isScrollControlled: isScrollControlled,
        builder: builder,
      );
    }
  }));
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  final contentRect = tester.getRect(find.byKey(_contentKey));
  final sheetRect = tester.getRect(find.byType(BottomSheet));
  Navigator.of(tester.element(find.byKey(_contentKey))).pop();
  await tester.pumpAndSettle();
  return (content: contentRect, sheet: sheetRect);
}

void main() {
  testWidgets('tapping the handle closes the sheet', (tester) async {
    final semantics = tester.ensureSemantics();
    late Future<void> closed;
    await _open(tester, (context) {
      closed = showZSheet<void>(context, builder: (_) => const Text('content'));
    });
    expect(find.text('content'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('Dismiss'));
    await tester.pumpAndSettle();

    expect(find.text('content'), findsNothing);
    await expectLater(closed, completion(isNull));
    semantics.dispose();
  });

  testWidgets('the handle keeps the 48×48 touch box and 32×4 bar',
      (tester) async {
    final semantics = tester.ensureSemantics();
    await _open(tester, (context) {
      showZSheet<void>(context, builder: (_) => const Text('content'));
    });

    final handle = find.bySemanticsLabel('Dismiss');
    expect(handle, findsOneWidget);
    expect(tester.getSize(handle), const Size(48, 48));

    final sheetRect = tester.getRect(find.byType(BottomSheet));
    final handleRect = tester.getRect(handle);
    expect(handleRect.top, sheetRect.top);
    expect(handleRect.center.dx, closeTo(sheetRect.center.dx, 0.001));

    final bar = find.descendant(of: handle, matching: find.byType(Container));
    expect(bar, findsOneWidget);
    expect(tester.getSize(bar), const Size(32, 4));
    final decoration =
        tester.widget<Container>(bar).decoration! as ShapeDecoration;
    final scheme = Theme.of(tester.element(bar)).colorScheme;
    expect(decoration.color, scheme.onSurfaceVariant);
    expect(decoration.shape, const StadiumBorder());
    semantics.dispose();
  });

  testWidgets('the handle is a single dismiss button for screen readers',
      (tester) async {
    final semantics = tester.ensureSemantics();
    await _open(tester, (context) {
      showZSheet<void>(context, builder: (_) => const Text('content'));
    });

    expect(find.semantics.byLabel('Dismiss').evaluate(), hasLength(1));
    final node = tester.getSemantics(find.bySemanticsLabel('Dismiss'));
    expect(node.getSemanticsData().label, 'Dismiss');
    expect(
      node,
      matchesSemantics(label: 'Dismiss', isButton: true, hasTapAction: true),
    );
    expect(node.childrenCount, 0);

    tester.semantics.tap(find.semantics.byLabel('Dismiss'));
    await tester.pumpAndSettle();
    expect(find.text('content'), findsNothing);
    semantics.dispose();
  });

  testWidgets('lays out a short sheet exactly like the framework handle',
      (tester) async {
    const Widget content = SizedBox(key: _contentKey, child: Text('content'));
    final framework = await _measureSheet(
      tester,
      frameworkHandle: true,
      isScrollControlled: false,
      builder: (_) => content,
    );
    final zgo = await _measureSheet(
      tester,
      frameworkHandle: false,
      isScrollControlled: false,
      builder: (_) => content,
    );
    expect(zgo.content, framework.content);
    expect(zgo.sheet, framework.sheet);
  });

  testWidgets(
      'lays out a tall scroll-controlled sheet exactly like the framework '
      'handle', (tester) async {
    Widget builder(BuildContext context) => SizedBox(
          key: _contentKey,
          height: MediaQuery.sizeOf(context).height * 0.6,
          child: const Text('content'),
        );
    final framework = await _measureSheet(
      tester,
      frameworkHandle: true,
      isScrollControlled: true,
      builder: builder,
    );
    final zgo = await _measureSheet(
      tester,
      frameworkHandle: false,
      isScrollControlled: true,
      builder: builder,
    );
    expect(zgo.content, framework.content);
    expect(zgo.sheet, framework.sheet);
  });

  testWidgets(
      'a non-scroll-controlled sheet keeps bounded height for a bare '
      'ListView', (tester) async {
    Future<double> viewportHeight({required bool frameworkHandle}) async {
      await tester.pumpWidget(_host((context) {
        Widget builder(BuildContext _) => ListView(
              children: [
                for (var i = 0; i < 40; i++)
                  ListTile(title: Text('row $i')),
              ],
            );
        if (frameworkHandle) {
          showModalBottomSheet<void>(
            context: context,
            showDragHandle: true,
            builder: builder,
          );
        } else {
          showZSheet<void>(context, builder: builder);
        }
      }));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final scrollable = find.descendant(
        of: find.byType(BottomSheet),
        matching: find.byType(Scrollable),
      );
      expect(scrollable, findsOneWidget);
      final size = tester.getSize(scrollable);
      expect(size.height.isFinite, isTrue);
      Navigator.of(tester.element(find.text('row 0'))).pop();
      await tester.pumpAndSettle();
      return size.height;
    }

    final frameworkHeight = await viewportHeight(frameworkHandle: true);
    final zgoHeight = await viewportHeight(frameworkHandle: false);
    expect(zgoHeight, frameworkHeight);
  });

  testWidgets('useRootNavigator decides which navigator hosts the sheet',
      (tester) async {
    final innerKey = GlobalKey<NavigatorState>();
    var useRoot = false;

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Navigator(
          key: innerKey,
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => Builder(
              builder: (context) => TextButton(
                onPressed: () => showZSheet<void>(
                  context,
                  useRootNavigator: useRoot,
                  builder: (_) => const Text('content'),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(innerKey),
        matching: find.byType(BottomSheet),
      ),
      findsOneWidget,
    );
    expect(
      Navigator.of(tester.element(find.text('content'))),
      same(innerKey.currentState),
    );
    Navigator.of(tester.element(find.text('content'))).pop();
    await tester.pumpAndSettle();

    useRoot = true;
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(innerKey),
        matching: find.byType(BottomSheet),
      ),
      findsNothing,
    );
    expect(
      Navigator.of(tester.element(find.text('content'))),
      same(tester.state<NavigatorState>(find.byType(Navigator).first)),
    );
  });

  testWidgets('the returned future receives the popped value', (tester) async {
    late Future<String?> picked;
    await _open(tester, (context) {
      picked = showZSheet<String>(
        context,
        builder: (sheetContext) => TextButton(
          onPressed: () => Navigator.pop(sheetContext, 'x'),
          child: const Text('pick'),
        ),
      );
    });
    await tester.tap(find.text('pick'));
    await tester.pumpAndSettle();
    await expectLater(picked, completion('x'));
  });

  testWidgets('a downward drag still dismisses from content and handle',
      (tester) async {
    final semantics = tester.ensureSemantics();
    Future<void> open() async {
      await _open(tester, (context) {
        showZSheet<void>(context, builder: (_) => const Text('content'));
      });
    }

    await open();
    await tester.drag(find.text('content'), const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(find.text('content'), findsNothing);

    await open();
    await tester.drag(find.bySemanticsLabel('Dismiss'), const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(find.text('content'), findsNothing);
    semantics.dispose();
  });

  testWidgets('a sheet already exiting ignores the handle tap', (tester) async {
    final semantics = tester.ensureSemantics();
    await _open(tester, (context) {
      showZSheet<void>(context, builder: (_) => const Text('content'));
    });
    expect(find.text('content'), findsOneWidget);

    // Tap the scrim to start the exit, then act on the handle one frame in.
    await tester.tapAt(const Offset(10, 10));
    await tester.pump();
    tester.semantics.performAction(
      find.semantics.byLabel('Dismiss'),
      SemanticsAction.tap,
      checkForAction: false,
    );
    await tester.pumpAndSettle();

    expect(find.text('open'), findsOneWidget);
    expect(find.text('content'), findsNothing);
    semantics.dispose();
  });
}
