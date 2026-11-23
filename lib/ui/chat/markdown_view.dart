import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:markdown/markdown.dart' as md;

import '../theme.dart';
import '../ui_settings.dart';
import '../widgets/pressable.dart';
import 'image_viewer_page.dart';
import 'source_highlight.dart';

/// Test counter (task 11-19 chat-scroll wave 2): how many [MarkdownBody]
/// instances this renderer constructed. The widget-instance memo must keep
/// repeated builds of unchanged input at zero. Never read by production code.
@visibleForTesting
int debugMarkdownBodiesBuilt = 0;

/// Markdown renderer matching the web client look: selectable
/// body text, inline code on a pill background, fenced code blocks with a
/// language tag, line count, copy button and collapse toggle in a
/// self-drawn header bar (collapsed by default).
///
/// Stateful since task 11-19 wave 2: the parsed [MarkdownBody] widget
/// instance is memoized and handed back on every rebuild whose `data` is
/// the identical string — Flutter's `identical` widget short-circuit then
/// skips the whole parse/build subtree. Legitimacy rests on the row
/// instance-immutability contract (chat-conventions §9): an unchanged row
/// carries the same `text` string instance. Style-relevant parameters
/// (body style / selectable / prose inset / highlight / image-resolver
/// and link-callback presence) invalidate; the callbacks themselves are
/// reached through State-stable trampolines that read the live [widget],
/// so they never force a re-parse. Theme / locale / text-scale flips
/// invalidate via [State.didChangeDependencies].
class AppMarkdown extends StatefulWidget {
  final String data;
  final bool selectable;

  /// Base style for prose. Chat bodies use the default [ZType.body]; compact
  /// surfaces (reasoning strips, sub-agent detail) pass [ZType.sub].
  final TextStyle bodyStyle;

  /// Workspace image resolver for `![alt](path)` references (design
  /// 09-29-file-preview §4.3). Null keeps the previous inert behavior —
  /// reasoning strips and other existing call sites pass nothing. Null
  /// results render the placeholder row (layout never collapses).
  final Future<Uint8List?> Function(String path)? imageResolver;

  /// Link taps (`[text](href)`). Null keeps links inert (existing call
  /// sites); the chat body dispatches local paths / http(s) links.
  final void Function(String href)? onLinkTap;

  /// Trailing inset for prose blocks (paragraphs, headings, blockquotes).
  /// The assistant body uses this to keep the text wrap width after the
  /// bubble dropped its own right margin (10-14 batch add-on: fenced code
  /// blocks span the full column, prose stays indented). Zero (default)
  /// keeps the previous full-bleed prose.
  final double proseRightInset;

  /// Fenced code blocks get syntax highlighting (task 10-18-file-preview
  /// S4, design §4.3). Off by default so every chat call site keeps its
  /// current plain rendering; the preview's markdown render view is the
  /// intended `true` caller (S5).
  final bool highlight;

  const AppMarkdown(
    this.data, {
    super.key,
    this.selectable = true,
    this.bodyStyle = ZType.body,
    this.imageResolver,
    this.onLinkTap,
    this.proseRightInset = 0,
    this.highlight = false,
  });

  @override
  State<AppMarkdown> createState() => _AppMarkdownState();
}

class _AppMarkdownState extends State<AppMarkdown> {
  /// Last constructed [MarkdownBody] subtree. Non-null = the memoized render
  /// of the current (data + style parameters); the identity short-circuit in
  /// [build] hands it back untouched.
  MarkdownBody? _body;

  @override
  void didUpdateWidget(AppMarkdown oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The callback identities are NOT part of this compare: both callbacks
    // are reached through the State-stable trampolines below, which read the
    // live [widget] at invocation time. Only their presence (whether the
    // MarkdownBody was wired with a handler at all) matters.
    if (!identical(widget.data, oldWidget.data) ||
        widget.bodyStyle != oldWidget.bodyStyle ||
        widget.selectable != oldWidget.selectable ||
        widget.proseRightInset != oldWidget.proseRightInset ||
        widget.highlight != oldWidget.highlight ||
        (widget.imageResolver == null) != (oldWidget.imageResolver == null) ||
        (widget.onLinkTap == null) != (oldWidget.onLinkTap == null)) {
      _body = null;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Theme / locale / text-scale flips restyle the cached subtree (ZInk
    // colors are baked into the style sheet, copy strings live in children).
    _body = null;
  }

  void _handleTapLink(String text, String? href, String? title) {
    final onLinkTap = widget.onLinkTap;
    if (onLinkTap != null && href != null && href.isNotEmpty) onLinkTap(href);
  }

  Widget _sizedImageBuilder(MarkdownImageConfig config) {
    final resolver = widget.imageResolver;
    if (resolver == null) return const SizedBox.shrink();
    return _MarkdownImage(path: config.uri.toString(), resolver: resolver);
  }

  @override
  Widget build(BuildContext context) {
    final cached = _body;
    if (cached != null) return cached;
    final body = widget.bodyStyle.copyWith(height: 1.6);
    final code = ZType.sub.copyWith(fontFamily: 'monospace');
    // Prose trailing inset (see [AppMarkdown.proseRightInset]); zero is the
    // flutter_markdown fallback value, so 0 keeps byte-identical layout.
    final prosePad = EdgeInsets.only(right: widget.proseRightInset);
    final styleSheet = MarkdownStyleSheet(
      p: body.copyWith(color: ZInk.solid(context)),
      pPadding: prosePad,
      h1: ZType.display.copyWith(height: 1.6),
      h1Padding: prosePad,
      h2: ZType.title.copyWith(height: 1.6),
      h2Padding: prosePad,
      h3: ZType.heading.copyWith(height: 1.6),
      h3Padding: prosePad,
      h4: ZType.bodyStrong.copyWith(height: 1.6),
      h4Padding: prosePad,
      code: code.copyWith(
        backgroundColor: ZInk.codeInlineBg(context),
        color: ZInk.solid(context),
      ),
      codeblockDecoration: const BoxDecoration(),
      blockquote: body.copyWith(color: ZInk.soft(context)),
      blockquoteDecoration: BoxDecoration(
        border: Border(
          left: BorderSide(
              color: ZInk.accentSoft(context, alpha: 0.5), width: 3),
        ),
      ),
      blockquotePadding: EdgeInsets.only(left: 12, right: widget.proseRightInset),
      listBullet: body.copyWith(color: ZInk.solid(context)),
      tableBody: ZType.sub.copyWith(color: ZInk.solid(context)),
      tableHead: ZType.sub.copyWith(
          fontWeight: FontWeight.w600, color: ZInk.solid(context)),
      tableBorder: TableBorder.all(color: ZInk.hairline(context), width: 1),
      tableCellsPadding:
          const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      horizontalRuleDecoration: BoxDecoration(
        border: Border(top: BorderSide(color: ZInk.hairline(context))),
      ),
      a: ZType.body.copyWith(
          color: ZInk.accent(context), decoration: TextDecoration.underline),
    );

    debugMarkdownBodiesBuilt++;
    final markdown = MarkdownBody(
      data: widget.data,
      selectable: widget.selectable,
      styleSheet: styleSheet,
      builders: {
        'code': _CodeBlockBuilder(
            codeStyle: code,
            highlight: widget.highlight,
            selectable: widget.selectable),
      },
      softLineBreak: true,
      sizedImageBuilder: widget.imageResolver == null
          ? null
          : _sizedImageBuilder,
      onTapLink: widget.onLinkTap == null ? null : _handleTapLink,
    );
    _body = markdown;
    return markdown;
  }
}

/// Async inline image for a markdown `![alt](path)` reference (design §4.3,
/// pattern aligned with chat_page's `_AttachmentViewState`): spinner while
/// the resolver runs, then the decoded image — tap opens the fullscreen
/// [ImageViewerPage] (bytes already in memory) — or a placeholder row with
/// the file name + failure copy. svg has no Flutter decoder (PRD non-goal),
/// so it goes straight to the placeholder without a fetch.
class _MarkdownImage extends StatefulWidget {
  final String path;
  final Future<Uint8List?> Function(String path) resolver;

  const _MarkdownImage({required this.path, required this.resolver});

  @override
  State<_MarkdownImage> createState() => _MarkdownImageState();
}

class _MarkdownImageState extends State<_MarkdownImage> {
  Uint8List? _bytes;
  bool _failed = false;

  bool get _isSvg => widget.path.toLowerCase().endsWith('.svg');

  String get _baseName => widget.path.split(RegExp(r'[\\/]')).last;

  @override
  void initState() {
    super.initState();
    if (!_isSvg) _load();
  }

  Future<void> _load() async {
    final bytes = await widget.resolver(widget.path);
    if (mounted) {
      setState(() {
        _bytes = bytes;
        _failed = bytes == null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isSvg || _failed) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              ZSymbols.image_not_supported,
              size: 16,
              color: ZInk.faint(context),
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                _isSvg
                    ? trP(context, 'chat.img.svgUnsupported', [_baseName])
                    : trP(context, 'chat.img.loadFailed', [_baseName]),
                style: ZType.caption.copyWith(color: ZInk.faint(context)),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      );
    }
    final bytes = _bytes;
    if (bytes == null) {
      return const Padding(
        padding: EdgeInsets.all(12),
        child: SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 1.5),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: InkWell(
        onTap: () => Navigator.of(context).push(
          zRoute(
            (_) => ImageViewerPage(bytes: bytes, fileName: widget.path),
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(ZRadius.field),
          child: ConstrainedBox(
            // Full-width contained block (markdown image rhythm);
            // the 48px floor keeps even tiny images a real tap target.
            constraints: const BoxConstraints(maxHeight: 280, minHeight: 48),
            // Decode at the laid-out width × dpr — the image is painted at
            // full column width, so anything above that is wasted pixels on
            // every decode. The parent constraint is the real width (pane
            // width in the dual-column embed); MediaQuery is only the
            // unbounded fallback.
            child: LayoutBuilder(
              builder: (context, constraints) {
                final width = constraints.maxWidth.isFinite
                    ? constraints.maxWidth
                    : MediaQuery.sizeOf(context).width;
                return Image.memory(
                  bytes,
                  fit: BoxFit.contain,
                  width: double.infinity,
                  cacheWidth:
                      (width * MediaQuery.devicePixelRatioOf(context)).round(),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _CodeBlockBuilder extends MarkdownElementBuilder {
  final TextStyle codeStyle;

  /// Shared [AppMarkdown.highlight]; false keeps the plain body exactly as
  /// before the parameter existed.
  final bool highlight;

  /// Shared [AppMarkdown.selectable]: chat rows turn it off so the block's
  /// text stops owning the long-press arena on the row's action sheet
  /// (M0, quote-comment-lite); the header copy button still copies.
  final bool selectable;

  _CodeBlockBuilder({
    required this.codeStyle,
    required this.highlight,
    required this.selectable,
  });

  @override
  Widget? visitElementAfter(md.Element element, TextStyle? preferredStyle) {
    // Language is encoded in the class attribute: `language-dart`.
    var language = '';
    final classAttr = element.attributes['class'];
    if (classAttr != null) {
      final match = RegExp(r'language-(\S+)').firstMatch(classAttr);
      if (match != null) language = match.group(1) ?? '';
    }
    final code = element.textContent;
    if (!code.contains('\n') && language.isEmpty) {
      // inline code: default styling
      return null;
    }
    return _CodeBlock(
        code: code,
        language: language,
        codeStyle: codeStyle,
        highlight: highlight,
        selectable: selectable);
  }
}

/// Fenced code blocks are collapsed by default: the header shows the
/// language, the line count and the copy button; tapping the header (or the
/// chevron) toggles the code body. Long agent dumps stop flooding the chat.
class _CodeBlock extends StatefulWidget {
  final String code;
  final String language;
  final TextStyle codeStyle;
  final bool highlight;
  final bool selectable;

  const _CodeBlock({
    required this.code,
    required this.language,
    required this.codeStyle,
    required this.highlight,
    required this.selectable,
  });

  @override
  State<_CodeBlock> createState() => _CodeBlockState();
}

class _CodeBlockState extends State<_CodeBlock> {
  var _expanded = false;

  @override
  Widget build(BuildContext context) {
    final code = widget.code;
    final lineCount = code.trim().isEmpty ? 0 : code.trim().split('\n').length;
    // Splash/tint shape follows the header: full tile radius collapsed, top
    // corners only while expanded (the body sits below the header).
    final headerRadius = _expanded
        ? const BorderRadius.vertical(top: Radius.circular(ZRadius.tile))
        : BorderRadius.circular(ZRadius.tile);
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: ZInk.codeBlockBg(context),
        // Tile radius (user-directed 10-14): the block is styled as a chat
        // card (reasoning/tool tile spec) — a deliberate exception to the
        // field radius otherwise used for embedded code/diff/kv blocks.
        // 2026-11-21: the hairline stroke is gone (no-stroke ruling).
        borderRadius: BorderRadius.circular(ZRadius.tile),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            decoration: BoxDecoration(
              color: ZInk.tile(context),
              borderRadius: headerRadius,
            ),
            child: ZPressHighlight(
              borderRadius: headerRadius,
              pressColor: ZInk.inset,
              child: InkWell(
                onTap: () => setState(() => _expanded = !_expanded),
                // Splash must follow the header's radius (collapsed = full
                // tile radius; expanded = top corners only, the body sits
                // below).
                customBorder: RoundedRectangleBorder(
                  borderRadius: headerRadius,
                ),
                // InkWell sits inside the highlight: the Theme suppression
                // only reaches descendants, so an outer InkWell would still
                // fire the global sparkle on the page material.
                child: Container(
                  // Header = shared chat-tile head geometry (ZTile): same height
                  // floor and horizontal inset as the reasoning/tool cards.
                  constraints: const BoxConstraints(minHeight: ZTile.headHeight),
                  padding: ZTile.head,
                  child: Row(
                    children: [
                      Text(
                        widget.language.isEmpty ? 'code' : widget.language,
                        style: ZType.sub.copyWith(
                          color: ZInk.muted(context),
                          fontFamily: 'monospace'),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        trP(context, 'chat.code.lines', ['$lineCount']),
                        style: ZType.sub.copyWith(color: ZInk.faint(context)),
                      ),
                      const Spacer(),
                      // The header shows only a glyph for copy; the wrapper gives
                      // TalkBack the action name without touching the hit box.
                      Semantics(
                        button: true,
                        label: tr(context, 'chat.copyCode'),
                        child: InkWell(
                          onTap: () {
                            Clipboard.setData(ClipboardData(text: code));
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(tr(context, 'chat.copied')),
                                duration: const Duration(seconds: 1),
                              ),
                            );
                          },
                          // Transparent touch box: 44 wide, and at least the
                          // shared chat-tile header floor (48 would grow the
                          // header past ZTile.headHeight and break
                          // reasoning/tool alignment).
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(
                              minWidth: zTouchWidth,
                              minHeight: ZTile.headHeight,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(2),
                              child: Icon(ZSymbols.content_copy,
                                  size: ZTile.iconSize,
                                  color: ZInk.faint(context)),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        _expanded ? ZSymbols.expand_less : ZSymbols.expand_more,
                        size: ZTile.iconSize,
                        color: ZInk.faint(context),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (_expanded)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.all(ZTile.headPadding),
              child: _body(context),
            ),
        ],
      ),
    );
  }

  /// Expanded body: a selectable [SelectableText] / rich twin by default, or
  /// the plain [Text] twins when [AppMarkdown.selectable] is off (chat rows —
  /// M0: the block must not own the row's long-press arena). Both shapes keep
  /// the horizontal scroll, the trimmed trailing newline; selection is the
  /// caller's choice, the header copy button works either way.
  Widget _body(BuildContext context) {
    final code = widget.code;
    final text =
        code.endsWith('\n') ? code.substring(0, code.length - 1) : code;
    final style = widget.codeStyle.copyWith(
      height: 1.5,
      color: ZInk.codeText(context),
    );
    final span = widget.highlight
        ? highlightSpan(context,
            text: text, language: widget.language, base: style)
        : null;
    if (!widget.selectable) {
      if (span == null) return Text(text, style: style);
      return Text.rich(span, style: style);
    }
    if (span == null) return SelectableText(text, style: style);
    return SelectableText.rich(span, style: style);
  }
}
