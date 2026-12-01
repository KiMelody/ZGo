import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('lib/ opens no framework drag handles outside showZSheet', () {
    final hits = <String>[];
    final files = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .map((file) => file.path.replaceAll(r'\', '/'))
        .where((path) =>
            path.endsWith('.dart') &&
            path != 'lib/ui/widgets/sheet_scaffold.dart')
        .toList()
      ..sort();
    for (final path in files) {
      final lines = File(path).readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (lines[i].contains('showDragHandle')) {
          hits.add('$path:${i + 1}');
        }
      }
    }
    expect(
      hits,
      isEmpty,
      reason: 'Open these sheets through showZSheet instead:\n'
          '${hits.join('\n')}',
    );
  });
}
