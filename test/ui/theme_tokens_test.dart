import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/ui/phase_pill.dart';
import 'package:zgo/ui/theme.dart';

/// WCAG 2.x relative-luminance math, independent of the token resolver on
/// purpose: a wrong brand hex must fail here, not stay self-consistent.
double _linearChannel(double channel) => channel <= 0.04045
    ? channel / 12.92
    : math.pow((channel + 0.055) / 1.055, 2.4).toDouble();

double contrastRatio(Color a, Color b) {
  double luminance(Color c) =>
      0.2126 * _linearChannel(c.r) +
      0.7152 * _linearChannel(c.g) +
      0.0722 * _linearChannel(c.b);
  final la = luminance(a);
  final lb = luminance(b);
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

/// The 2026-09-19 ZInk slots: every light/dark pair comes from the
/// theme-zai-* value table (design.md §1/§3, direct lifts). These asserts
/// pin both branches so a token drift breaks here, not on a device.
void main() {
  Color slot(BuildContext c, Color Function(BuildContext) f) => f(c);

  Future<(Color, Color)> capture(
      WidgetTester tester, Color Function(BuildContext) f) async {
    // A bare Theme ancestor, not MaterialApp: MaterialApp animates theme
    // swaps (AnimatedTheme), so Theme.of right after the swap still answers
    // with the outgoing palette and dependents don't rebuild per tick.
    var dark = const Color(0x00000000);
    var light = const Color(0x00000000);
    await tester.pumpWidget(Theme(
      data: buildDarkTheme(),
      child: Builder(
          builder: (c) {
            dark = slot(c, f);
            return const SizedBox.shrink();
          }),
    ));
    await tester.pumpWidget(Theme(
      data: buildLightTheme(),
      child: Builder(
          builder: (c) {
            light = slot(c, f);
            return const SizedBox.shrink();
          }),
    ));
    return (dark, light);
  }

  testWidgets('card / barTrack / barTrackSoft / dangerTone branch', (tester) async {
    final (darkCard, lightCard) =
        await capture(tester, ZInk.card);
    expect(darkCard, ZColors.darkCard);
    expect(lightCard, ZColors.lightCard);

    final (darkTrack, lightTrack) = await capture(tester, ZInk.barTrack);
    expect(darkTrack, const Color(0x1AFFFFFF)); // bg-surface-hover
    expect(lightTrack, const Color(0x0D0D0D0D));

    final (darkSoft, lightSoft) =
        await capture(tester, ZInk.barTrackSoft);
    expect(darkSoft, const Color(0x0DFFFFFF)); // bg-surface
    expect(lightSoft, const Color(0x080D0D0D));

    final (darkDanger, lightDanger) =
        await capture(tester, ZInk.dangerTone);
    expect(darkDanger, ZColors.danger);
    expect(lightDanger, ZColors.dangerLight);
  });

  testWidgets('status foreground tones stay readable in light mode',
      (tester) async {
    final (darkSuccess, lightSuccess) =
        await capture(tester, ZInk.successTone);
    expect(darkSuccess, ZColors.success);
    expect(lightSuccess, ZColors.pillSuccessFgLight);

    final (darkWarning, lightWarning) =
        await capture(tester, ZInk.warningTone);
    expect(darkWarning, ZColors.warning);
    // --color-warning literal from the theme-zai-light bundle —
    // the same value light mode uses for --color-usage-chart-5.
    expect(lightWarning, ZColors.usageOrangeLight);
  });

  testWidgets('usage accents deepen in light mode (official direct lifts)',
      (tester) async {
    final (darkBlue, lightBlue) = await capture(tester, ZInk.usageBlue);
    expect(darkBlue, const Color(0xFF4099FF));
    expect(lightBlue, const Color(0xFF0B7FFF));

    final (darkOrange, lightOrange) =
        await capture(tester, ZInk.usageOrange);
    expect(darkOrange, const Color(0xFFFF8A30));
    expect(lightOrange, const Color(0xFFE07B00));

    final (darkGreen, lightGreen) = await capture(tester, ZInk.usageGreen);
    expect(darkGreen, const Color(0xFF87D9A4));
    expect(lightGreen, const Color(0xFF166B32));
  });

  testWidgets('status pill surfaces pair with their foregrounds',
      (tester) async {
    // 2026-11-21 split: opaque container + contrasting ink. The running
    // pair and the success container pair are independent slots now.
    final (darkRunBg, lightRunBg) =
        await capture(tester, ZInk.pillRunningBg);
    expect(darkRunBg, const Color(0xFF062A4D));
    expect(lightRunBg, const Color(0xFFD8E2FF));

    final (darkRunFg, lightRunFg) =
        await capture(tester, ZInk.pillRunningFg);
    expect(darkRunFg, const Color(0xFF7CC4FF));
    expect(lightRunFg, const Color(0xFF0E448E));

    final (darkDone, lightDone) =
        await capture(tester, ZInk.pillSuccessContainerBg);
    expect(darkDone, const Color(0xFF024D13));
    expect(lightDone, const Color(0xFFD5E8CF));

    final (darkDoneFg, lightDoneFg) =
        await capture(tester, ZInk.pillSuccessFg);
    expect(darkDoneFg, const Color(0xFF94FA8D));
    expect(lightDoneFg, const Color(0xFF005313));

    final (darkGlyph, lightGlyph) =
        await capture(tester, ZInk.iconNeutral);
    expect(darkGlyph, ZColors.neutral300);
    expect(lightGlyph, ZColors.neutral500);
  });

  testWidgets('solid PhasePill pairs container and foreground per phase',
      (tester) async {
    Future<(Color, Color)> pumpPill(String phase) async {
      await tester.pumpWidget(Theme(
        data: buildDarkTheme(),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Center(child: PhasePill(label: 'x', phase: phase, solid: true)),
        ),
      ));
      final box = tester.widget<Container>(find.descendant(
        of: find.byType(PhasePill),
        matching: find.byType(Container),
      ));
      final color = (box.decoration! as BoxDecoration).color!;
      final label = tester.widget<Text>(find.text('x'));
      return (color, label.style!.color!);
    }

    final (doneBg, doneFg) = await pumpPill('completedSuccess');
    expect(doneBg, const Color(0xFF024D13));
    expect(doneFg, const Color(0xFF94FA8D));

    final (runBg, runFg) = await pumpPill('running');
    expect(runBg, const Color(0xFF062A4D));
    expect(runFg, const Color(0xFF7CC4FF));

    // Idle / unknown phases ride the inset tier with the soft ink.
    final (idleBg, idleFg) = await pumpPill('completedInterrupted');
    expect(idleBg, ZColors.darkInset);
    expect(idleFg, ZColors.neutral300);

    // Error keeps the danger 15% wash.
    final (errBg, errFg) = await pumpPill('error');
    expect(errBg, ZColors.danger.withValues(alpha: 0.15));
    expect(errFg, ZColors.danger);
  });

  testWidgets('inset tier and divider strength', (tester) async {
    final (darkInset, lightInset) = await capture(tester, ZInk.inset);
    expect(darkInset, ZColors.darkInset);
    expect(lightInset, ZColors.lightInset);

    final (darkDivider, lightDivider) =
        await capture(tester, ZInk.divider);
    expect(darkDivider, const Color(0x24E5E5E5)); // onSurface 14%
    expect(lightDivider, const Color(0x240D0D0D)); // border base 14%

    // Theme-level list dividers: same strength plus the FlClash 14dp insets.
    final darkTheme = buildDarkTheme();
    expect(darkTheme.dividerTheme.color, const Color(0x24E5E5E5));
    expect(darkTheme.dividerTheme.thickness, 1);
    expect(darkTheme.dividerTheme.space, 1);
    expect(darkTheme.dividerTheme.indent, 14);
    expect(darkTheme.dividerTheme.endIndent, 14);

    final lightTheme = buildLightTheme();
    expect(lightTheme.dividerTheme.color, const Color(0x240D0D0D));
    expect(lightTheme.dividerTheme.indent, 14);
    expect(lightTheme.dividerTheme.endIndent, 14);
  });

  test('card stroke is gone; light keeps one soft shadow', () {
    final dark = zCardTheme(Brightness.dark);
    final light = zCardTheme(Brightness.light);
    final darkShape = dark.shape! as RoundedRectangleBorder;
    final lightShape = light.shape! as RoundedRectangleBorder;
    expect(darkShape.side, BorderSide.none);
    expect(lightShape.side, BorderSide.none);
    expect(darkShape.borderRadius, BorderRadius.circular(ZRadius.tile));
    expect(dark.elevation, 0);
    expect(light.elevation, 1);
    expect(light.shadowColor, const Color(0x0F000000));
    expect(light.surfaceTintColor, Colors.transparent);

    // Dialogs ride the Sheet tier.
    final dialog = zDialogTheme(Brightness.dark).shape!
        as RoundedRectangleBorder;
    expect(dialog.borderRadius, BorderRadius.circular(ZRadius.large));
  });

  testWidgets('FAB and slider themes ride the brand/ghost pair (B10/B11)',
      (tester) async {
    final dark = buildDarkTheme();
    final light = buildLightTheme();

    // FAB: brand fill + white glyph on both modes — the same pairing as the
    // device-card running badge (the M3 default falls back to the
    // text-color primary here, white-on-white). Dark keeps sky500; light
    // rides the 2026-11-23 brand blue.
    expect(dark.floatingActionButtonTheme.backgroundColor, ZColors.sky500);
    expect(dark.floatingActionButtonTheme.foregroundColor, Colors.white);
    expect(light.floatingActionButtonTheme.backgroundColor,
        ZColors.brandLight);
    expect(light.floatingActionButtonTheme.foregroundColor, Colors.white);

    // Slider: active track + thumb = brand accent; inactive track = the
    // mode's ZInk.ghost so it stays visible on the page background (the
    // M3 default picks the card color, ~1.3:1 against dark background).
    expect(dark.sliderTheme.activeTrackColor, ZColors.sky500);
    expect(dark.sliderTheme.thumbColor, ZColors.sky500);
    expect(light.sliderTheme.activeTrackColor, ZColors.brandLight);
    expect(light.sliderTheme.thumbColor, ZColors.brandLight);
    final (darkGhost, lightGhost) = await capture(tester, ZInk.ghost);
    expect(dark.sliderTheme.inactiveTrackColor, darkGhost);
    expect(light.sliderTheme.inactiveTrackColor, lightGhost);
    // Pin the ghost slots themselves so the context-free mirror in
    // _base() cannot drift silently.
    expect(darkGhost, ZColors.neutral200.withValues(alpha: 0.30));
    expect(lightGhost, ZColors.neutral700.withValues(alpha: 0.40));
    // Drag bubble rides the same accent as the active track.
    expect(dark.sliderTheme.valueIndicatorColor, ZColors.sky500);
    expect(light.sliderTheme.valueIndicatorColor, ZColors.brandLight);
  });

  test('light brand wiring: switch track + focus ring use brandLight', () {
    final dark = buildDarkTheme();
    final light = buildLightTheme();

    expect(light.switchTheme.trackColor!.resolve({WidgetState.selected}),
        ZColors.brandLight);
    expect(dark.switchTheme.trackColor!.resolve({WidgetState.selected}),
        ZColors.sky500);
    // The off track stays on the hairline border tone, not the brand fill.
    expect(light.switchTheme.trackColor!.resolve(<WidgetState>{}),
        const Color(0x1A0D0D0D));
    expect(dark.switchTheme.trackColor!.resolve(<WidgetState>{}),
        const Color(0x1AFFFFFF));

    expect(
      (light.inputDecorationTheme.focusedBorder! as OutlineInputBorder)
          .borderSide
          .color,
      ZColors.brandLight,
    );
    expect(
      (dark.inputDecorationTheme.focusedBorder! as OutlineInputBorder)
          .borderSide
          .color,
      ZColors.sky500,
    );
    // Unfocused border is untouched by the lift.
    expect(
      (light.inputDecorationTheme.enabledBorder! as OutlineInputBorder)
          .borderSide
          .color,
      const Color(0x1A0D0D0D),
    );
  });

  testWidgets('brand accent slots keep dark values and lighten light',
      (tester) async {
    final (darkAccent, lightAccent) = await capture(tester, ZInk.accent);
    expect(darkAccent, ZColors.sky500);
    expect(lightAccent, ZColors.brandLight);

    final (darkBright, lightBright) =
        await capture(tester, ZInk.accentBright);
    expect(darkBright, ZColors.sky400);
    expect(lightBright, ZColors.brandLight);

    final (darkDeep, lightDeep) = await capture(tester, ZInk.accentDeep);
    expect(darkDeep, ZColors.sky600);
    expect(lightDeep, ZColors.brandLight);

    // Text-tier slots: dark keeps the original sky family, light deepens so
    // 11-14px brand text clears AA on the tile / inset / brand-tint ladder.
    final (darkText, lightText) = await capture(tester, ZInk.accentText);
    expect(darkText, ZColors.sky500);
    expect(lightText, ZColors.brandLightDeep);

    final (darkBrightText, lightBrightText) =
        await capture(tester, ZInk.accentBrightText);
    expect(darkBrightText, ZColors.sky400);
    expect(lightBrightText, ZColors.brandLightDeep);
  });

  testWidgets('accent soft slots keep their base and explicit alpha',
      (tester) async {
    Future<(Color, Color)> captureSoft(
        Color Function(BuildContext, double) f, double alpha) async {
      var dark = const Color(0x00000000);
      var light = const Color(0x00000000);
      await tester.pumpWidget(Theme(
        data: buildDarkTheme(),
        child: Builder(builder: (c) {
          dark = f(c, alpha);
          return const SizedBox.shrink();
        }),
      ));
      await tester.pumpWidget(Theme(
        data: buildLightTheme(),
        child: Builder(builder: (c) {
          light = f(c, alpha);
          return const SizedBox.shrink();
        }),
      ));
      return (dark, light);
    }

    // The two tints must keep their own dark base: swapping them would keep
    // every assertion above green while the UI changes color.
    final (darkSoft, lightSoft) =
        await captureSoft((c, a) => ZInk.accentSoft(c, alpha: a), 0.12);
    expect(darkSoft.withValues(alpha: 1), ZColors.sky500);
    expect(darkSoft.a, closeTo(0.12, 1e-6));
    expect(lightSoft.withValues(alpha: 1), ZColors.brandLight);
    expect(lightSoft.a, closeTo(0.12, 1e-6));

    final (darkBrightSoft, lightBrightSoft) =
        await captureSoft((c, a) => ZInk.accentBrightSoft(c, alpha: a), 0.10);
    expect(darkBrightSoft.withValues(alpha: 1), ZColors.sky400);
    expect(darkBrightSoft.a, closeTo(0.10, 1e-6));
    expect(lightBrightSoft.withValues(alpha: 1), ZColors.brandLight);
    expect(lightBrightSoft.a, closeTo(0.10, 1e-6));
  });

  test('light brand accent clears WCAG AA on the light surface ladder', () {
    // Text-tier surfaces (page / card / white): 4.5:1.
    expect(contrastRatio(ZColors.brandLight, Colors.white),
        greaterThanOrEqualTo(4.5));
    expect(contrastRatio(ZColors.brandLight, ZColors.lightBackground),
        greaterThanOrEqualTo(4.5));
    expect(contrastRatio(ZColors.brandLight, ZColors.lightCard),
        greaterThanOrEqualTo(4.5));
    // White glyphs on the brand fill (FAB, switch track, running badge).
    expect(contrastRatio(Colors.white, ZColors.brandLight),
        greaterThanOrEqualTo(4.5));
    // Sidebar / tile / inset are below the body-text bar for brandLight: the
    // sidebar archive glyph and group dot are non-text controls (WCAG 1.4.11,
    // 3:1). 4.411:1 on the sidebar passes at the glyph threshold and is
    // deliberately below 4.5 — icon-only affordance.
    expect(contrastRatio(ZColors.brandLight, ZColors.lightSidebar),
        greaterThanOrEqualTo(3.0));
    expect(contrastRatio(ZColors.brandLight, ZColors.lightSecondary),
        greaterThanOrEqualTo(3.0));
    expect(contrastRatio(ZColors.brandLight, ZColors.lightInset),
        greaterThanOrEqualTo(3.0));

    // Text-tier deepened tone for the tile / inset ladder and the brand-tint
    // containers the chips actually paint. The tint bases mirror the call
    // sites: the workflow chip (12%) and the outline phase pill (15%) tint on
    // accentBrightText, whose light value is brandLightDeep; the vision pill
    // (10%) and the compact timeline marker (10%) tint on accentSoft, whose
    // light base is brandLight; the quota banner is danger 15% over inset.
    Color tinted(Color base, Color surface, double alpha) => Color.alphaBlend(
        base.withValues(alpha: alpha), surface);
    expect(contrastRatio(ZColors.brandLightDeep, ZColors.lightSecondary),
        greaterThanOrEqualTo(4.5));
    expect(contrastRatio(ZColors.brandLightDeep, ZColors.lightInset),
        greaterThanOrEqualTo(4.5));
    for (final bg in [
      // workflow_run status chip: accentBrightText @12% over the page.
      tinted(ZColors.brandLightDeep, ZColors.lightBackground, 0.12),
      // non-solid PhasePill: accentBrightText @15% over page / card.
      tinted(ZColors.brandLightDeep, ZColors.lightBackground, 0.15),
      tinted(ZColors.brandLightDeep, ZColors.lightCard, 0.15),
      // vision capability pill: accentSoft @10% over the page.
      tinted(ZColors.brandLight, ZColors.lightBackground, 0.10),
      // compact timeline marker: accentSoft @10% over the page.
      tinted(ZColors.brandLight, ZColors.lightBackground, 0.10),
      // quota banner: danger @15% over ZInk.inset.
      tinted(ZColors.danger, ZColors.lightInset, 0.15),
    ]) {
      expect(contrastRatio(ZColors.brandLightDeep, bg),
          greaterThanOrEqualTo(4.5));
    }
    // Regression guard: brandLight itself is short on the tile, which is why
    // the text slot exists. Collapsing brandLightDeep back onto brandLight
    // must break here instead of shipping 4.33:1 tiles.
    expect(contrastRatio(ZColors.brandLight, ZColors.lightSecondary),
        lessThan(4.5));
  });

  testWidgets('off-peak violet + card-border tokens (D1/D4)', (tester) async {
    // D4: the light user bubble reads the official 10% card border (the
    // weaker 8% tile hairline was the pre-closeout value).
    final (darkBorder, lightBorder) = await capture(tester, ZInk.cardBorder);
    expect(lightBorder, const Color(0x1A0D0D0D)); // --color-border light
    expect(darkBorder, const Color(0x1AFFFFFF)); // dark theme outline pair

    // D1: official idle-task pair (violet-600 / violet-50, resolved from
    // oklch 54.1% .281 293.009 / 96.9% .016 293.756).
    expect(ZColors.violet600, const Color(0xFF7F22FE));
    expect(ZColors.violet50, const Color(0xFFF5F3FF));
  });
}
