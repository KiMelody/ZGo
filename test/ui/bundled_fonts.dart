import 'dart:io';

import 'package:flutter/services.dart';

import 'package:zgo/ui/theme.dart';

/// Loads the bundled app family (regular/medium/semi-bold) so fixture widths
/// match the device instead of the 1em-box test font.
///
/// Shared by every narrow-width test that measures real glyphs
/// (`overflow_smoke_test.dart`, `provider_settings_page_test.dart`,
/// `task_list_header_test.dart`). Keep it out of page test files: loading the
/// real fonts changes the text metrics of every case in that file.
Future<void> loadBundledFonts() async {
  final loader = FontLoader(zFontFamily);
  for (final weight in ['Regular', 'Medium', 'SemiBold']) {
    final bytes =
        File('assets/fonts/NotoSansSC-$weight.ttf').readAsBytesSync();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
  }
  await loader.load();
}
