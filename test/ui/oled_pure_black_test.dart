import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:zgo/notifications/keepalive_controller.dart';
import 'package:zgo/state/device_store.dart';
import 'package:zgo/ui/settings_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/settings_group.dart';

/// OLED option (2026-11-21): the backdrop stays #000000 while surfaces lift
/// onto the four-tier ladder (#191A1C card / #252528 tile / #333335 inset /
/// #0E0E10 sidebar / #161618 inline code / #101012 code block). This
/// replaces the 11-19 half-step micro-ladder, which could not separate card
/// from block on pure black. Text, borders, tracks and status pills keep
/// their normal dark values.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('buildDarkTheme oled surfaces', () {
    test('oled keeps the backdrop black and lifts surfaces on the ladder',
        () {
      final oled = buildDarkTheme(oled: true);

      // Backdrop: #000000 (OLED pixels off).
      expect(oled.colorScheme.surface, const Color(0xFF000000));

      // Surface ladder: card step, not pure black.
      expect(
          oled.colorScheme.surfaceContainerHighest, const Color(0xFF191A1C));
      expect(oled.scaffoldBackgroundColor, const Color(0xFF000000));
      expect(oled.appBarTheme.backgroundColor, const Color(0xFF000000));
      expect(oled.bottomSheetTheme.backgroundColor, const Color(0xFF191A1C));
      expect(oled.popupMenuTheme.color, const Color(0xFF191A1C));
      expect(oled.inputDecorationTheme.fillColor, const Color(0xFF191A1C));
      expect(oled.extension<ZOledFlag>()?.isPureBlack, isTrue);

      // Functional layers keep their normal dark values: borders/tracks
      // stay visible on a black backdrop, snackbars use the card step and
      // flip their ink. Dividers use the 14% structural strength.
      expect(oled.dividerTheme.color, const Color(0x24E5E5E5));
      expect(oled.dividerTheme.indent, 14);
      expect(oled.dividerTheme.endIndent, 14);
      expect(oled.snackBarTheme.backgroundColor, const Color(0xFF191A1C));
      expect(oled.snackBarTheme.contentTextStyle?.color, ZColors.neutral200);
    });

    test('non-oled dark theme keeps the slot mapping', () {
      final dark = buildDarkTheme();

      expect(dark.colorScheme.surface, ZColors.darkBackground);
      expect(dark.colorScheme.surfaceContainerHighest, ZColors.darkCard);
      expect(dark.scaffoldBackgroundColor, ZColors.darkBackground);
      expect(dark.appBarTheme.backgroundColor, ZColors.darkBackground);
      expect(dark.bottomSheetTheme.backgroundColor, ZColors.darkCard);
      expect(dark.popupMenuTheme.color, ZColors.darkCard);
      expect(dark.inputDecorationTheme.fillColor, ZColors.darkCard);
      expect(dark.extension<ZOledFlag>(), isNull);
      expect(dark.snackBarTheme.backgroundColor, ZColors.neutral50);
      expect(dark.snackBarTheme.contentTextStyle?.color, ZColors.neutral950);
    });

    test('light theme never carries the flag', () {
      final light = buildLightTheme();

      expect(light.extension<ZOledFlag>(), isNull);
      expect(light.scaffoldBackgroundColor, ZColors.lightBackground);
      expect(light.colorScheme.surface, ZColors.lightBackground);
    });

    test('card / dialog widget themes follow the flag', () {
      expect(zCardTheme(Brightness.dark, oled: true).color,
          const Color(0xFF191A1C));
      expect(zDialogTheme(Brightness.dark, oled: true).backgroundColor,
          const Color(0xFF191A1C));

      expect(zCardTheme(Brightness.dark).color, ZColors.darkCard);
      expect(zDialogTheme(Brightness.dark).backgroundColor, ZColors.darkCard);
      expect(zCardTheme(Brightness.light).color, ZColors.lightCard);
      expect(zCardTheme(Brightness.light, oled: true).color,
          ZColors.lightCard);
    });
  });

  group('ZInk oled branches', () {
    Future<Color> capture(WidgetTester tester, ThemeData data,
        Color Function(BuildContext) slot) async {
      var color = const Color(0x00000000);
      await tester.pumpWidget(Theme(
        data: data,
        child: Builder(builder: (c) {
          color = slot(c);
          return const SizedBox.shrink();
        }),
      ));
      return color;
    }

    testWidgets('surface slots lift to the oled four-tier ladder',
        (tester) async {
      final oled = buildDarkTheme(oled: true);

      // Each slot maps to its ladder step.
      expect(await capture(tester, oled, ZInk.tile), const Color(0xFF252528));
      expect(await capture(tester, oled, ZInk.card), const Color(0xFF191A1C));
      expect(
          await capture(tester, oled, ZInk.inset), const Color(0xFF333335));
      expect(await capture(tester, oled, ZInk.codeInlineBg),
          const Color(0xFF161618));
      expect(await capture(tester, oled, ZInk.codeBlockBg),
          const Color(0xFF101012));
      expect(
          await capture(tester, oled, ZInk.sidebar), const Color(0xFF0E0E10));

      // Functional tokens are not surfaces: they stay translucent white.
      expect(await capture(tester, oled, ZInk.hairline),
          const Color(0x14FFFFFF));
      expect(await capture(tester, oled, ZInk.cardBorder),
          const Color(0x1AFFFFFF));
      expect(await capture(tester, oled, ZInk.barTrack),
          const Color(0x1AFFFFFF));
    });

    testWidgets('non-oled dark keeps the four-tier ladder', (tester) async {
      final dark = buildDarkTheme();

      expect(await capture(tester, dark, ZInk.tile), ZColors.darkSecondary);
      expect(await capture(tester, dark, ZInk.card), ZColors.darkCard);
      expect(await capture(tester, dark, ZInk.inset), ZColors.darkInset);
      expect(await capture(tester, dark, ZInk.codeInlineBg),
          ZColors.darkCodeInline);
      expect(await capture(tester, dark, ZInk.codeBlockBg),
          ZColors.darkCodeBlock);
      expect(await capture(tester, dark, ZInk.sidebar), ZColors.darkSidebar);
    });

    testWidgets('light branches map to the light ladder', (tester) async {
      final light = buildLightTheme();

      expect(await capture(tester, light, ZInk.tile), ZColors.lightSecondary);
      expect(await capture(tester, light, ZInk.card), ZColors.lightCard);
      expect(await capture(tester, light, ZInk.inset), ZColors.lightInset);
      expect(await capture(tester, light, ZInk.codeInlineBg),
          ZColors.lightCodeInline);
      expect(await capture(tester, light, ZInk.codeBlockBg),
          ZColors.lightCodeBlock);
      expect(await capture(tester, light, ZInk.sidebar), ZColors.lightSidebar);
    });
  });

  group('ThemeController oled persistence', () {
    test('default off and round-trips through SharedPreferences', () async {
      SharedPreferences.setMockInitialValues({});
      final theme = ThemeController();
      await theme.load();
      expect(theme.oledBlack, isFalse);

      await theme.setOledBlack(true);
      final reloaded = ThemeController();
      await reloaded.load();
      expect(reloaded.oledBlack, isTrue);

      await reloaded.setOledBlack(false);
      final again = ThemeController();
      await again.load();
      expect(again.oledBlack, isFalse);
    });
  });

  group('SettingsPage oled switch', () {
    Widget host(SettingsPage page, UiSettings ui, ThemeController theme) =>
        MaterialApp(
          theme: buildLightTheme(),
          darkTheme: buildDarkTheme(),
          themeMode: theme.mode,
          builder: (context, child) =>
              UiSettingsProvider(settings: ui, child: child!),
          home: page,
        );

    testWidgets('toggles the setting and disables in light mode',
        (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final store = DeviceStore();
      final theme = ThemeController();
      final ui = UiSettings()..locale = 'en-US';
      await tester.pumpWidget(host(
          SettingsPage(
              store: store,
              theme: theme,
              ui: ui,
              keepalive: KeepAliveController()),
          ui,
          theme));
      await tester.pumpAndSettle();

      // English finished strings (not raw keys) — i18n.md §2.10.
      expect(find.text('Pure black background (OLED)'), findsOneWidget);
      expect(find.text('Only applies in dark mode'), findsOneWidget);

      await tester.tap(find.widgetWithText(
          ZSettingsSwitchRow, 'Pure black background (OLED)'));
      await tester.pumpAndSettle();
      expect(theme.oledBlack, isTrue);
      expect(
          tester
              .widget<ZSettingsSwitchRow>(find.widgetWithText(
                  ZSettingsSwitchRow, 'Pure black background (OLED)'))
              .value,
          isTrue);

      // Light mode greys the row out but keeps the persisted value so a
      // return to dark restores the user's choice.
      await tester.tap(find.text('Light'));
      await tester.pumpAndSettle();
      final tile = tester.widget<ZSettingsSwitchRow>(find.widgetWithText(
          ZSettingsSwitchRow, 'Pure black background (OLED)'));
      expect(theme.mode, ThemeMode.light);
      expect(tile.onChanged, isNull);
      expect(tile.value, isTrue);
    });
  });
}