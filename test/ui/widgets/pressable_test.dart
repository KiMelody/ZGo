import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/widgets/pressable.dart';

/// Press feedback (design 11-21 §3.5): self-painted tint, the 120ms scroll
/// delay, the 0.99 card scale, kept keyboard focus and the reduced-motion
/// short circuit. Timing is driven with explicit [WidgetTester.pump] steps.
void main() {
  // ZInk.tile in the plain dark theme (ZColors.darkSecondary).
  const press = ZColors.darkSecondary;

  Widget app(Widget child, {bool disableAnimations = false}) {
    return MaterialApp(
      theme: buildDarkTheme(),
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: disableAnimations),
        child: Scaffold(body: child),
      ),
    );
  }

  /// Current painted tint of the press layer inside [host].
  Color tintOf(WidgetTester tester, Type host) {
    final layer = find
        .descendant(
          of: find.byType(host),
          matching: find.byType(AnimatedContainer),
        )
        .first;
    final decorated = find
        .descendant(of: layer, matching: find.byType(DecoratedBox))
        .first;
    final box = tester.widget<DecoratedBox>(decorated);
    return (box.decoration as BoxDecoration).color!;
  }

  ListView overflowingRows(void Function() onTap) {
    return ListView(
      children: [
        for (var i = 0; i < 40; i++)
          ZPressRow(
            onTap: onTap,
            child: SizedBox(height: 60, child: Text('row $i')),
          ),
      ],
    );
  }

  testWidgets('scroll container: 120ms delay, then a 200ms fade-in',
      (tester) async {
    await tester.pumpWidget(app(overflowingRows(() {})));
    final gesture =
        await tester.startGesture(tester.getCenter(find.text('row 0')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(tintOf(tester, ZPressRow).a, 0,
        reason: 'still inside the delay window');
    await tester.pump(const Duration(milliseconds: 70)); // t = 120ms
    expect(tintOf(tester, ZPressRow).a, 0,
        reason: 'the fade starts on the frame that arms it');
    await tester.pump(const Duration(milliseconds: 10)); // t = 130ms
    expect(tintOf(tester, ZPressRow).a, greaterThan(0),
        reason: 'timer fired, fade is under way');
    await tester.pump(const Duration(milliseconds: 220)); // t = 350ms
    expect(tintOf(tester, ZPressRow).toARGB32(), press.toARGB32(),
        reason: '120ms delay + 200ms fade done');
    await gesture.up();
    await tester.pump();
  });

  testWidgets('no scrollable ancestor: tint lights immediately', (tester) async {
    await tester.pumpWidget(app(
      Center(
        child: ZPressRow(
          onTap: () {},
          child: const SizedBox(width: 200, height: 60),
        ),
      ),
    ));
    final gesture =
        await tester.startGesture(tester.getCenter(find.byType(ZPressRow)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));
    expect(tintOf(tester, ZPressRow).a, greaterThan(0));
    await gesture.up();
    await tester.pump();
  });

  testWidgets('drag after the delay cancels the tint and the tap',
      (tester) async {
    var taps = 0;
    await tester.pumpWidget(app(overflowingRows(() => taps++)));
    final gesture =
        await tester.startGesture(tester.getCenter(find.text('row 0')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 10));
    expect(tintOf(tester, ZPressRow).a, greaterThan(0));
    await gesture.moveBy(const Offset(0, -60));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(tintOf(tester, ZPressRow).a, 0,
        reason: 'tap cancel runs the 250ms fade-out');
    expect(taps, 0, reason: 'a scroll start must not fire the tap');
    await gesture.up();
    await tester.pump();
  });

  testWidgets('ZPressHighlight: delayed tint, slop cancel, pointer up',
      (tester) async {
    await tester.pumpWidget(app(
      ListView(
        children: [
          ZPressHighlight(
            child: SizedBox(height: 80, child: Text('tile')),
          ),
          for (var i = 0; i < 40; i++)
            SizedBox(height: 60, child: Text('filler $i')),
        ],
      ),
    ));
    final gesture =
        await tester.startGesture(tester.getCenter(find.text('tile')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(tintOf(tester, ZPressHighlight).a, 0);
    await tester.pump(const Duration(milliseconds: 70));
    await tester.pump(const Duration(milliseconds: 10));
    expect(tintOf(tester, ZPressHighlight).a, greaterThan(0));

    // Past kTouchSlop the pointer belongs to the scroll view.
    await gesture.moveBy(const Offset(0, -kTouchSlop - 20));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(tintOf(tester, ZPressHighlight).a, 0);
    await gesture.up();
    await tester.pump();

    // A plain down/up round trip also clears.
    final second =
        await tester.startGesture(tester.getCenter(find.text('tile')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 10));
    expect(tintOf(tester, ZPressHighlight).a, greaterThan(0));
    await second.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(tintOf(tester, ZPressHighlight).a, 0);
  });

  testWidgets('ZPressHighlight keeps the inner ExpansionTile working',
      (tester) async {
    await tester.pumpWidget(app(
      Center(
        child: ZPressHighlight(
          child: ExpansionTile(
            title: const Text('head'),
            children: const [Text('body')],
          ),
        ),
      ),
    ));
    expect(find.text('body'), findsNothing);
    await tester.tap(find.text('head'));
    await tester.pumpAndSettle();
    expect(find.text('body'), findsOneWidget);
  });

  testWidgets('onTap and onLongPress each fire once', (tester) async {
    var taps = 0;
    var longs = 0;
    await tester.pumpWidget(app(
      Center(
        child: ZPressRow(
          onTap: () => taps++,
          onLongPress: () => longs++,
          child: const SizedBox(width: 200, height: 60, child: Text('row')),
        ),
      ),
    ));
    await tester.tap(find.text('row'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(taps, 1);
    await tester.longPress(find.text('row'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(longs, 1);
    expect(taps, 1, reason: 'a long press must not also tap');
  });

  testWidgets('disabled row (no callbacks) never tints', (tester) async {
    await tester.pumpWidget(app(
      Center(
        child: ZPressRow(
          child: const SizedBox(width: 200, height: 60, child: Text('row')),
        ),
      ),
    ));
    final gesture =
        await tester.startGesture(tester.getCenter(find.text('row')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tintOf(tester, ZPressRow).a, 0);
    await gesture.up();
    await tester.pump();
  });

  testWidgets('keyboard focus keeps a visible overlay', (tester) async {
    await tester.pumpWidget(app(
      Center(
        child: ZPressRow(
          onTap: () {},
          child: const SizedBox(width: 200, height: 60, child: Text('row')),
        ),
      ),
    ));
    final ink = tester.widget<InkWell>(find.byType(InkWell).first);
    final overlay = ink.overlayColor!;
    expect(overlay.resolve({WidgetState.focused})!.a, greaterThan(0),
        reason: 'focus must stay visible');
    expect(overlay.resolve({WidgetState.pressed}), Colors.transparent);
    expect(overlay.resolve({WidgetState.hovered}), Colors.transparent);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final primary = FocusManager.instance.primaryFocus;
    expect(primary, isNotNull);
    final inkElement = tester.element(find.byType(InkWell).first);
    var inside = false;
    primary!.context!.visitAncestorElements((element) {
      if (element == inkElement) {
        inside = true;
        return false;
      }
      return true;
    });
    expect(inside, isTrue,
        reason: 'Tab must land on the row itself, not a sibling');

    // The card shares the same overlay contract.
    await tester.pumpWidget(app(
      Center(
        child: ZPressableCard(
          onTap: () {},
          child: const SizedBox(width: 200, height: 60, child: Text('card')),
        ),
      ),
    ));
    final cardInk = tester.widget<InkWell>(find.byType(InkWell).first);
    expect(
      cardInk.overlayColor!.resolve({WidgetState.focused})!.a,
      greaterThan(0),
      reason: 'focus must stay visible on the card',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final cardFocus = FocusManager.instance.primaryFocus;
    expect(cardFocus, isNotNull);
    final cardInkElement = tester.element(find.byType(InkWell).first);
    var cardInside = false;
    cardFocus!.context!.visitAncestorElements((element) {
      if (element == cardInkElement) {
        cardInside = true;
        return false;
      }
      return true;
    });
    expect(cardInside, isTrue,
        reason: 'Tab must land on the card itself, not a sibling');
  });

  testWidgets('ZPressHighlight suppresses the ripple but keeps focus color',
      (tester) async {
    await tester.pumpWidget(app(
      Center(
        child: ZPressHighlight(
          child: SizedBox(width: 200, height: 60, child: Text('tile')),
        ),
      ),
    ));
    final host = tester.element(find.byType(ZPressHighlight));
    final ambient = Theme.of(host);
    final themed = tester.widget<Theme>(
      find
          .descendant(of: find.byType(ZPressHighlight), matching: find.byType(Theme))
          .first,
    );
    expect(themed.data.splashFactory, NoSplash.splashFactory);
    expect(themed.data.splashColor, Colors.transparent);
    expect(themed.data.highlightColor, Colors.transparent);
    expect(themed.data.focusColor, ambient.focusColor);
  });

  testWidgets('reduced motion skips the delay and lands immediately',
      (tester) async {
    await tester.pumpWidget(app(overflowingRows(() {}), disableAnimations: true));
    final gesture =
        await tester.startGesture(tester.getCenter(find.text('row 0')));
    await tester.pump();
    expect(tintOf(tester, ZPressRow).toARGB32(), press.toARGB32());
    await gesture.up();
    await tester.pump();
    expect(tintOf(tester, ZPressRow).a, 0);
  });

  testWidgets('ZPressableCard scales to 0.99 unless scale is false',
      (tester) async {
    await tester.pumpWidget(app(
      Center(
        child: ZPressableCard(
          onTap: () {},
          child: const SizedBox(width: 200, height: 80, child: Text('card')),
        ),
      ),
    ));
    final gesture =
        await tester.startGesture(tester.getCenter(find.text('card')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));
    expect(tester.widget<AnimatedScale>(find.byType(AnimatedScale)).scale, 0.99);
    expect(tintOf(tester, ZPressableCard).toARGB32(), press.toARGB32());
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.widget<AnimatedScale>(find.byType(AnimatedScale)).scale, 1);
  });

  testWidgets('ZPressableCard(scale: false) tints without scaling',
      (tester) async {
    await tester.pumpWidget(app(
      Center(
        child: ZPressableCard(
          scale: false,
          onTap: () {},
          child: const SizedBox(width: 200, height: 80, child: Text('card')),
        ),
      ),
    ));
    final gesture =
        await tester.startGesture(tester.getCenter(find.text('card')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));
    expect(tester.widget<AnimatedScale>(find.byType(AnimatedScale)).scale, 1);
    expect(tintOf(tester, ZPressableCard).a, greaterThan(0));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 300));
  });

  testWidgets('never-scrollable list: tint lights immediately', (tester) async {
    await tester.pumpWidget(app(
      ListView(
        physics: const NeverScrollableScrollPhysics(),
        children: [
          ZPressRow(
            onTap: () {},
            child: const SizedBox(height: 60, child: Text('row')),
          ),
        ],
      ),
    ));
    final gesture =
        await tester.startGesture(tester.getCenter(find.text('row')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));
    expect(tintOf(tester, ZPressRow).a, greaterThan(0),
        reason: 'no scroll offset can be accepted, so no delay applies');
    await gesture.up();
    await tester.pump();
  });

  testWidgets('pointer cancel clears the tint', (tester) async {
    await tester.pumpWidget(app(overflowingRows(() {})));
    final gesture =
        await tester.startGesture(tester.getCenter(find.text('row 0')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 10));
    expect(tintOf(tester, ZPressRow).a, greaterThan(0));
    await gesture.cancel();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(tintOf(tester, ZPressRow).a, 0);
  });

  testWidgets('ZPressHighlight(enabled: false) never tints', (tester) async {
    await tester.pumpWidget(app(
      Center(
        child: ZPressHighlight(
          enabled: false,
          child: SizedBox(width: 200, height: 60, child: Text('tile')),
        ),
      ),
    ));
    final gesture =
        await tester.startGesture(tester.getCenter(find.text('tile')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tintOf(tester, ZPressHighlight).a, 0);
    await gesture.up();
    await tester.pump();
  });

  testWidgets('disposing before the delay clears the timer', (tester) async {
    await tester.pumpWidget(app(overflowingRows(() {})));
    final gesture =
        await tester.startGesture(tester.getCenter(find.text('row 0')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pumpWidget(app(const SizedBox()));
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pump();
  });
}
