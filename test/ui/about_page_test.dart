import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'package:zgo/ui/about_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';
import 'package:zgo/ui/widgets/settings_group.dart';

/// About page migration contract (design 4.2 / implement 2.2): version line,
/// the four link rows inside one ZSettingsGroup with 18 tail icons, and the
/// licence row opening the licence page.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('plugins.flutter.io/url_launcher');

  Widget host(Widget page, {String locale = 'zh-CN'}) => MaterialApp(
        theme: buildDarkTheme(),
        builder: (context, child) => CardTheme(
          data: zCardTheme(Theme.of(context).brightness),
          child: UiSettingsProvider(
            settings: UiSettings()..locale = locale,
            child: child!,
          ),
        ),
        home: page,
      );

  Future<void> pumpAbout(WidgetTester tester,
      {String locale = 'zh-CN'}) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(host(const AboutPage(), locale: locale));
    await tester.pumpAndSettle();
  }

  setUp(() {
    PackageInfo.setMockInitialValues(
      appName: 'ZGo',
      packageName: 'org.songsong.zgo',
      version: '1.16.8',
      buildNumber: '34',
      buildSignature: '',
    );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  testWidgets('shows the mocked version and build number', (tester) async {
    await pumpAbout(tester);

    expect(find.text('版本 1.16.8 (34)'), findsOneWidget);
  });

  testWidgets('the three external links launch their URLs', (tester) async {
    final launched = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      final uri = call.arguments['url'] as String? ??
          (call.arguments as Map?)?['url'] as String?;
      expect(call.method, 'launch');
      launched.add(uri!);
      return true;
    });
    await pumpAbout(tester);

    await tester.tap(find.text('GitHub 仓库'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('隐私政策'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('服务条款'));
    await tester.pumpAndSettle();

    expect(launched, [
      'https://github.com/KiMelody/ZGo',
      'https://privacy.songsong.org/',
      'https://privacy.songsong.org/tos.html',
    ]);
  });

  testWidgets('the licence row opens the licence page', (tester) async {
    await pumpAbout(tester);

    await tester.tap(find.text('开源许可'));
    await tester.pumpAndSettle();

    expect(find.byType(LicensePage), findsOneWidget);
    expect(find.text('1.16.8+34'), findsOneWidget);
  });

  testWidgets('link rows are one group with 18 tail icons', (tester) async {
    await pumpAbout(tester);

    expect(find.byType(ZSettingsGroup), findsOneWidget);
    expect(find.byType(ZSettingsRow), findsNWidgets(4));

    for (final icon in [ZSymbols.open_in_new, ZSymbols.chevron_right]) {
      expect(
        tester.widget<Icon>(find.byIcon(icon).first).size,
        ZSettingsRow.trailingIconSize,
      );
    }
  });

  testWidgets('English locale picks the English legal pages', (tester) async {
    final launched = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      launched.add((call.arguments as Map)['url'] as String);
      return true;
    });
    await pumpAbout(tester, locale: 'en-US');

    await tester.tap(find.text('Privacy policy'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Terms of Service'));
    await tester.pumpAndSettle();

    expect(launched, [
      'https://privacy.songsong.org/en.html',
      'https://privacy.songsong.org/tos-en.html',
    ]);
  });
}
