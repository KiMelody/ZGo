import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/ui/chat/chat_page.dart';
import 'package:zgo/ui/chat/chat_preview.dart';
import 'package:zgo/ui/chat/file_preview_page.dart';
import 'package:zgo/ui/chat/file_read_result.dart';
import 'package:zgo/ui/chat/image_viewer_page.dart';
import 'package:zgo/ui/chat/pdf_preview_page.dart';
import 'package:zgo/ui/theme.dart';
import 'package:zgo/ui/ui_settings.dart';

import '../../helpers/chat_role_fakes.dart';

/// 32x32 PNG — a real hit box and a valid decode target.
final Uint8List kPng32 = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAKklEQVR4nO3NQQkAAAgE'
    'sItqJCMZzRQ+hMH+S/WcikAgEAgEAoFAIPgSLPH0wFuCZjkoAAAAAElFTkSuQmCC');

Widget _wrap(Widget child, {String locale = 'zh-CN'}) => MaterialApp(
      theme: buildDarkTheme(),
      darkTheme: buildDarkTheme(),
      builder: (context, child) => UiSettingsProvider(
        settings: UiSettings()..locale = locale,
        child: child!,
      ),
      home: child,
    );

/// One-tap host for the in-memory dispatch: the button lives under the
/// app's navigator, exactly like the attachment/artifact cards.
class _OpenButton extends StatelessWidget {
  const _OpenButton({
    required this.fileName,
    required this.bytes,
    this.mimeType,
  });

  final String fileName;
  final Uint8List bytes;
  final String? mimeType;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: TextButton(
          onPressed: () => openAttachmentBytes(
            context,
            fileName: fileName,
            bytes: bytes,
            mimeType: mimeType,
          ),
          child: const Text('open'),
        ),
      ),
    );
  }
}

Future<void> _pumpOpen(
  WidgetTester tester, {
  required String fileName,
  required Uint8List bytes,
  String? mimeType,
  String locale = 'zh-CN',
}) async {
  await tester.pumpWidget(_wrap(
    _OpenButton(fileName: fileName, bytes: bytes, mimeType: mimeType),
    locale: locale,
  ));
  await tester.tap(find.text('open'));
  // One frame: the route builds its first (loading) frame. The pdf page's
  // asset load / WebView must never be reached (platform views cannot host
  // in widget tests) — callers tear the tree down before any further pump.
  await tester.pump();
}

Future<void> _teardown(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

/// Programmed attachment bytes through the conversation transport — the
/// attachment/artifact read path (not the gateway's workspace file port).
class _AttachmentTransport extends RecordingConversationTransport {
  _AttachmentTransport() : super((_, __) {}, () => false);

  final List<String> refs = [];
  Uint8List bytes = Uint8List(0);
  String? mediaType;
  Object? error;
  Completer<({Uint8List bytes, String? mediaType})>? pending;

  @override
  Future<({Uint8List bytes, String? mediaType})> attachmentRead(
    String sessionId, {
    required String ref,
  }) async {
    refs.add(ref);
    final gate = pending;
    if (gate != null) return gate.future;
    final error = this.error;
    if (error != null) throw error;
    return (bytes: bytes, mediaType: mediaType);
  }
}

class _AttachmentGateway extends FakeChatGateway {
  _AttachmentGateway(this.transport);

  final _AttachmentTransport transport;

  @override
  ConversationTransport get conversationCommands => transport;
}

Future<void> _pumpAttachmentCard(
  WidgetTester tester,
  _AttachmentTransport transport,
  List<Map<String, dynamic>> attachments, {
  String locale = 'zh-CN',
}) async {
  final gateway = _AttachmentGateway(transport);
  await tester.pumpWidget(_wrap(
    ChatPage(host: gateway, sessionId: 's1', title: 't'),
    locale: locale,
  ));
  gateway.feedSnapshot([
    {
      'rowId': 1,
      'kind': 'userInput',
      'text': '看附件',
      'attachments': attachments,
    },
  ]);
  await tester.pumpAndSettle();
}

Future<void> _pumpArtifactRow(
  WidgetTester tester,
  _AttachmentTransport transport,
  Map<String, dynamic> artifact,
) async {
  final gateway = _AttachmentGateway(transport);
  await tester.pumpWidget(
    _wrap(ChatPage(host: gateway, sessionId: 's1', title: 't')),
  );
  gateway.feedSnapshot([
    {
      'rowId': 1,
      'kind': 'userInput',
      'text': '生成产物',
      'state': 'done',
    },
    {'rowId': 2, 'kind': 'artifact', ...artifact},
  ]);
  await tester.pumpAndSettle();
}

Map<String, dynamic> _artifact({
  String displayName = 'report.pdf',
  String artifactType = 'pdf',
  String mimeType = 'application/pdf',
  int sizeBytes = 2048,
  String ref = 'a1',
  String state = 'current',
}) =>
    {
      'displayName': displayName,
      'logicalArtifactKey': displayName,
      'artifactType': artifactType,
      'mimeType': mimeType,
      'sizeBytes': sizeBytes,
      'ref': ref,
      'state': state,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final pdfBytes = Uint8List.fromList(utf8.encode('%PDF-1.4 fake body'));

  group('openAttachmentBytes routing (R1/R2 memory dispatch)', () {
    testWidgets('png lands on the fullscreen image viewer', (tester) async {
      await _pumpOpen(
        tester,
        fileName: 'shot.png',
        bytes: kPng32,
        mimeType: 'image/png',
      );

      final viewer = tester.widget<ImageViewerPage>(
        find.byType(ImageViewerPage, skipOffstage: false),
      );
      expect(viewer.fileName, 'shot.png');
      expect(identical(viewer.bytes, kPng32), isTrue);
      await _teardown(tester);
    });

    testWidgets('pdf lands on PdfPreviewPage with memory read callbacks',
        (tester) async {
      await _pumpOpen(
        tester,
        fileName: 'doc.pdf',
        bytes: pdfBytes,
        mimeType: 'application/pdf',
      );

      final page = tester.widget<PdfPreviewPage>(find.byType(PdfPreviewPage, skipOffstage: false));
      expect(page.path, 'doc.pdf');
      expect((await page.stat('doc.pdf')).size, pdfBytes.length);
      expect(
        await page.readRange('doc.pdf', 1, 3),
        pdfBytes.sublist(1, 4),
      );
      expect(
        await page.readMediaDataUrl('doc.pdf'),
        'data:application/pdf;base64,${base64Encode(pdfBytes)}',
      );
      await _teardown(tester);
    });

    for (final entry in const {
      'page.html': FilePreviewRender.html,
      'page.htm': FilePreviewRender.html,
      'notes.md': FilePreviewRender.markdown,
      'notes.markdown': FilePreviewRender.markdown,
      'logo.svg': FilePreviewRender.svg,
      'notes.txt': FilePreviewRender.plainText,
      'data.json': FilePreviewRender.plainText,
    }.entries) {
      testWidgets('${entry.key} lands on ${entry.value.name}',
          (tester) async {
        final bytes = Uint8List.fromList(utf8.encode('hello ${entry.key}'));
        await _pumpOpen(tester, fileName: entry.key, bytes: bytes);

        expect(find.byType(FilePreviewPage, skipOffstage: false), findsOneWidget);
        final page =
            tester.widget<FilePreviewPage>(find.byType(FilePreviewPage, skipOffstage: false));
        expect(page.render, entry.value);
        expect(page.path, entry.key);
        final text = await page.readText(entry.key);
        expect(text.text, 'hello ${entry.key}');
        expect(text.totalBytes, bytes.length);
        expect(text.truncated, isFalse);
        expect(await page.readMediaDataUrl(entry.key), isNull);
        await _teardown(tester);
      });
    }

    testWidgets('sub-resource reads miss instead of re-reading the main file',
        (tester) async {
      await _pumpOpen(
        tester,
        fileName: 'notes.md',
        bytes: Uint8List.fromList(utf8.encode('# title')),
      );

      final page = tester.widget<FilePreviewPage>(find.byType(FilePreviewPage, skipOffstage: false));
      final main = await page.readText('notes.md');
      expect(main.text, '# title');
      final sub = await page.readText('style.css');
      expect(sub.text, isNull);
      expect(sub.failure, FileReadFailure.notFound);
      await _teardown(tester);
    });

    testWidgets('extension-less names fall back to the mime type',
        (tester) async {
      await _pumpOpen(
        tester,
        fileName: 'report',
        bytes: pdfBytes,
        mimeType: 'application/pdf',
      );
      expect(find.byType(PdfPreviewPage, skipOffstage: false), findsOneWidget);
      await _teardown(tester);

      await _pumpOpen(
        tester,
        fileName: 'notes',
        bytes: Uint8List.fromList(utf8.encode('# md')),
        mimeType: 'text/markdown',
      );
      final page = tester.widget<FilePreviewPage>(find.byType(FilePreviewPage, skipOffstage: false));
      expect(page.render, FilePreviewRender.markdown);
      await _teardown(tester);

      await _pumpOpen(
        tester,
        fileName: 'picture',
        bytes: kPng32,
        mimeType: 'image/png',
      );
      expect(find.byType(ImageViewerPage, skipOffstage: false), findsOneWidget);
      await _teardown(tester);
    });

    testWidgets('the name extension wins over a conflicting mime type',
        (tester) async {
      await _pumpOpen(
        tester,
        fileName: 'notes.md',
        bytes: Uint8List.fromList(utf8.encode('# md')),
        mimeType: 'image/png',
      );
      final page = tester.widget<FilePreviewPage>(find.byType(FilePreviewPage, skipOffstage: false));
      expect(page.render, FilePreviewRender.markdown);
      await _teardown(tester);
    });

    testWidgets('blacklisted extensions push nothing', (tester) async {
      await _pumpOpen(
        tester,
        fileName: 'clip.mp4',
        bytes: Uint8List.fromList([0, 1, 2, 3]),
        mimeType: 'video/mp4',
      );

      expect(find.byType(ImageViewerPage, skipOffstage: false), findsNothing);
      expect(find.byType(FilePreviewPage, skipOffstage: false), findsNothing);
      expect(find.byType(PdfPreviewPage, skipOffstage: false), findsNothing);
      expect(
        tester.state<NavigatorState>(find.byType(Navigator)).canPop(),
        isFalse,
      );
    });

    testWidgets('parameterized pdf mime type falls back to PdfPreviewPage',
        (tester) async {
      await _pumpOpen(
        tester,
        fileName: 'report',
        bytes: pdfBytes,
        mimeType: 'application/pdf; charset=binary',
      );
      expect(find.byType(PdfPreviewPage, skipOffstage: false), findsOneWidget);
      await _teardown(tester);
    });

    testWidgets('extension-less video mime type pushes nothing',
        (tester) async {
      await _pumpOpen(
        tester,
        fileName: 'clip',
        bytes: Uint8List.fromList([0, 1, 2, 3]),
        mimeType: 'video/mp4',
      );
      expect(find.byType(ImageViewerPage, skipOffstage: false), findsNothing);
      expect(find.byType(FilePreviewPage, skipOffstage: false), findsNothing);
      expect(find.byType(PdfPreviewPage, skipOffstage: false), findsNothing);
      expect(
        tester.state<NavigatorState>(find.byType(Navigator)).canPop(),
        isFalse,
      );
    });
  });

  group('attachment card preview (R1)', () {
    testWidgets('pdf attachment taps through attachmentRead into the pdf page',
        (tester) async {
      final transport = _AttachmentTransport()
        ..bytes = pdfBytes
        ..mediaType = 'application/pdf';
      await _pumpAttachmentCard(tester, transport, [
        {
          'ref': 'r1',
          'fileName': 'doc.pdf',
          'mime': 'application/pdf',
        },
      ]);

      await tester.tap(find.text('doc.pdf'));
      // One frame only: the pdf page must stay in its loading phase (the
      // asset load / WebView cannot host in widget tests).
      await tester.pump();

      expect(transport.refs, ['r1']);
      expect(find.byType(PdfPreviewPage, skipOffstage: false), findsOneWidget);
      expect(
        tester.widget<PdfPreviewPage>(find.byType(PdfPreviewPage, skipOffstage: false)).path,
        'doc.pdf',
      );
      await _teardown(tester);
    });

    testWidgets('text attachment opens the plainText preview', (tester) async {
      final transport = _AttachmentTransport()
        ..bytes = Uint8List.fromList(utf8.encode('hello notes'))
        ..mediaType = 'text/plain';
      await _pumpAttachmentCard(tester, transport, [
        {
          'ref': 'r2',
          'fileName': 'notes.txt',
          'mime': 'text/plain',
        },
      ]);

      await tester.tap(find.text('notes.txt'));
      await tester.pump();
      await tester.pump();

      expect(transport.refs, ['r2']);
      final page = tester.widget<FilePreviewPage>(find.byType(FilePreviewPage, skipOffstage: false));
      expect(page.render, FilePreviewRender.plainText);
      expect((await page.readText('notes.txt')).text, 'hello notes');
      await _teardown(tester);
    });

    testWidgets('video attachment stays inert', (tester) async {
      final transport = _AttachmentTransport();
      await _pumpAttachmentCard(tester, transport, [
        {
          'ref': 'v1',
          'fileName': 'clip.mp4',
          'mime': 'video/mp4',
        },
      ]);

      await tester.tap(find.text('clip.mp4'));
      await tester.pump();

      expect(transport.refs, isEmpty);
      expect(find.byType(FilePreviewPage, skipOffstage: false), findsNothing);
      expect(find.byType(ImageViewerPage, skipOffstage: false), findsNothing);
    });

    testWidgets('extension-less video attachment stays inert by mime',
        (tester) async {
      final transport = _AttachmentTransport();
      await _pumpAttachmentCard(tester, transport, [
        {
          'ref': 'v2',
          'fileName': 'clip',
          'mime': 'video/mp4',
        },
      ]);

      await tester.tap(find.text('clip'));
      await tester.pump();

      expect(transport.refs, isEmpty);
      expect(find.byType(FilePreviewPage, skipOffstage: false), findsNothing);
      expect(find.byType(ImageViewerPage, skipOffstage: false), findsNothing);
    });

    testWidgets('a known over-cap size shows the limit copy without a read',
        (tester) async {
      final transport = _AttachmentTransport();
      await _pumpAttachmentCard(tester, transport, [
        {
          'ref': 'r3',
          'fileName': 'huge.pdf',
          'mime': 'application/pdf',
          'size': previewReadCapBytes + 1,
        },
      ]);

      await tester.tap(find.text('huge.pdf'));
      await tester.pump();

      expect(transport.refs, isEmpty);
      expect(find.text('文件超过预览大小上限'), findsOneWidget);
      expect(find.byType(PdfPreviewPage, skipOffstage: false), findsNothing);
    });

    testWidgets('bytes over the cap after the read are rejected too',
        (tester) async {
      final transport = _AttachmentTransport()
        ..bytes = Uint8List(previewReadCapBytes + 1)
        ..mediaType = 'application/pdf';
      await _pumpAttachmentCard(tester, transport, [
        {
          'ref': 'r4',
          'fileName': 'huge.pdf',
          'mime': 'application/pdf',
        },
      ]);

      await tester.tap(find.text('huge.pdf'));
      await tester.pump();
      await tester.pump();

      expect(transport.refs, ['r4']);
      expect(find.text('文件超过预览大小上限'), findsOneWidget);
      expect(find.byType(PdfPreviewPage, skipOffstage: false), findsNothing);
    });

    testWidgets('a failed read surfaces the attachment copy', (tester) async {
      final transport = _AttachmentTransport()..error = StateError('boom');
      await _pumpAttachmentCard(tester, transport, [
        {
          'ref': 'r5',
          'fileName': 'notes.txt',
          'mime': 'text/plain',
        },
      ]);

      await tester.tap(find.text('notes.txt'));
      await tester.pumpAndSettle();

      expect(transport.refs, ['r5']);
      expect(find.text('无法读取附件 notes.txt'), findsOneWidget);
      expect(find.byType(FilePreviewPage, skipOffstage: false), findsNothing);
    });

    testWidgets('the failure copy is real English', (tester) async {
      final transport = _AttachmentTransport()..error = StateError('boom');
      await _pumpAttachmentCard(
        tester,
        transport,
        [
          {
            'ref': 'r6',
            'fileName': 'notes.txt',
            'mime': 'text/plain',
          },
        ],
        locale: 'en-US',
      );

      await tester.tap(find.text('notes.txt'));
      await tester.pump();
      await tester.pump();

      expect(find.text('Could not read attachment notes.txt'), findsOneWidget);
    });

    testWidgets('repeated taps while opening only fire one attachmentRead',
        (tester) async {
      final gate = Completer<({Uint8List bytes, String? mediaType})>();
      final transport = _AttachmentTransport()..pending = gate;
      await _pumpAttachmentCard(tester, transport, [
        {
          'ref': 'r7',
          'fileName': 'notes.txt',
          'mime': 'text/plain',
        },
      ]);

      await tester.tap(find.text('notes.txt'));
      await tester.pump();
      await tester.tap(find.text('notes.txt'));
      await tester.pump();

      expect(transport.refs, ['r7']);
      gate.complete((
        bytes: Uint8List.fromList(utf8.encode('once')),
        mediaType: 'text/plain',
      ));
      await tester.pump();
      await tester.pump();
      expect(find.byType(FilePreviewPage, skipOffstage: false), findsOneWidget);
      await _teardown(tester);
    });
  });

  group('artifact row (R2)', () {
    testWidgets('renders displayName, type and size, and opens the pdf',
        (tester) async {
      final transport = _AttachmentTransport()
        ..bytes = pdfBytes
        ..mediaType = 'application/pdf';
      await _pumpArtifactRow(tester, transport, _artifact());

      expect(find.text('report.pdf'), findsOneWidget);
      expect(find.text('pdf · 2.0 KB'), findsOneWidget);
      // The unknown-kind placeholder must not swallow the row.
      expect(find.text('该消息类型暂不支持'), findsNothing);

      await tester.tap(find.text('report.pdf'));
      await tester.pump();

      expect(transport.refs, ['a1']);
      expect(find.byType(PdfPreviewPage, skipOffstage: false), findsOneWidget);
      await _teardown(tester);
    });

    testWidgets('markdown artifacts open the markdown render kind',
        (tester) async {
      final transport = _AttachmentTransport()
        ..bytes = Uint8List.fromList(utf8.encode('# artifact'))
        ..mediaType = 'text/markdown';
      await _pumpArtifactRow(
        tester,
        transport,
        _artifact(
          displayName: 'notes.md',
          artifactType: 'md',
          mimeType: 'text/markdown',
        ),
      );

      await tester.tap(find.text('notes.md'));
      await tester.pump();

      expect(transport.refs, ['a1']);
      final page = tester.widget<FilePreviewPage>(find.byType(FilePreviewPage, skipOffstage: false));
      expect(page.render, FilePreviewRender.markdown);
      expect((await page.readText('notes.md')).text, '# artifact');
      await _teardown(tester);
    });

    testWidgets('office containers keep the card but never open',
        (tester) async {
      final transport = _AttachmentTransport();
      await _pumpArtifactRow(
        tester,
        transport,
        _artifact(
          displayName: 'deck.pptx',
          artifactType: 'pptx',
          mimeType:
              'application/vnd.openxmlformats-officedocument.presentationml.presentation',
          sizeBytes: 3 * 1024 * 1024,
        ),
      );

      expect(find.text('deck.pptx'), findsOneWidget);
      expect(find.text('pptx · 3.0 MB'), findsOneWidget);
      await tester.tap(find.text('deck.pptx'));
      await tester.pump();

      expect(transport.refs, isEmpty);
      expect(find.byType(FilePreviewPage, skipOffstage: false), findsNothing);
      expect(find.byType(PdfPreviewPage, skipOffstage: false), findsNothing);
    });

    testWidgets('non-current rows keep the card but never open',
        (tester) async {
      final transport = _AttachmentTransport();
      await _pumpArtifactRow(
        tester,
        transport,
        _artifact(state: 'superseded'),
      );

      await tester.tap(find.text('report.pdf'));
      await tester.pump();

      expect(transport.refs, isEmpty);
      expect(find.byType(PdfPreviewPage, skipOffstage: false), findsNothing);
    });

    testWidgets('over-cap artifacts show the limit copy without a read',
        (tester) async {
      final transport = _AttachmentTransport();
      await _pumpArtifactRow(
        tester,
        transport,
        _artifact(sizeBytes: previewReadCapBytes + 1),
      );

      await tester.tap(find.text('report.pdf'));
      await tester.pump();

      expect(transport.refs, isEmpty);
      expect(find.text('文件超过预览大小上限'), findsOneWidget);
    });

    testWidgets('a failed artifact read surfaces the artifact copy',
        (tester) async {
      final transport = _AttachmentTransport()..error = StateError('boom');
      await _pumpArtifactRow(tester, transport, _artifact());

      await tester.tap(find.text('report.pdf'));
      await tester.pump();
      await tester.pump();

      expect(transport.refs, ['a1']);
      expect(find.text('无法读取产物 report.pdf'), findsOneWidget);
    });

    testWidgets(
        'extension-less pdf artifact still opens PdfPreviewPage when read '
        'returns application/octet-stream', (tester) async {
      final transport = _AttachmentTransport()
        ..bytes = pdfBytes
        ..mediaType = 'application/octet-stream';
      await _pumpArtifactRow(
        tester,
        transport,
        _artifact(
          displayName: 'summary',
          artifactType: 'pdf',
          mimeType: 'application/pdf',
        ),
      );

      await tester.tap(find.text('summary'));
      await tester.pump();

      expect(transport.refs, ['a1']);
      expect(find.byType(PdfPreviewPage, skipOffstage: false), findsOneWidget);
      await _teardown(tester);
    });
  });
}
