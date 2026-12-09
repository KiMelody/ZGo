import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

export 'z_symbols.dart';

/// Design tokens from the ZCode Web Remote Control
/// bundle (`theme-zai-dark` / `:root` light). The page uses a Tailwind
/// neutral gray scale with a sky-blue brand accent. Values below are the
/// oklch scale resolved to sRGB.
class ZColors {
  ZColors._();

  // Tailwind neutral scale (oklch L, chroma 0 → resolved to gray).
  static const neutral50 = Color(0xFFFAFAFA);
  static const neutral100 = Color(0xFFF5F5F5);
  static const neutral200 = Color(0xFFE5E5E5);
  static const neutral300 = Color(0xFFD4D4D4);
  static const neutral400 = Color(0xFFA3A3A3);
  static const neutral500 = Color(0xFF737373);
  static const neutral600 = Color(0xFF525252);
  static const neutral700 = Color(0xFF404040);
  static const neutral800 = Color(0xFF262626);
  static const neutral900 = Color(0xFF171717);
  static const neutral950 = Color(0xFF0A0A0A);

  // Surfaces — the four-tier ladder (page / card / block / inset) plus the
  // dual-pane sidebar, which keeps its own relative step (dark lifts above
  // the page, light sits below it).
  static const darkBackground = Color(0xFF131315);
  static const darkCard = Color(0xFF252628);
  /// Tile-class surfaces nested inside a card (reasoning / tool / queue).
  static const darkSecondary = Color(0xFF323235);
  /// Fourth tier: stateless pills and press tints on tile surfaces.
  static const darkInset = Color(0xFF404042);
  /// Dual-pane left column (--workspace-sidebar-panel-width area).
  static const darkSidebar = Color(0xFF1B1B1D);
  static const lightBackground = Color(0xFFF0EEF1);
  static const lightCard = Color(0xFFFCF8F9);
  static const lightSecondary = Color(0xFFE9E7EA);
  static const lightInset = Color(0xFFDBD9DD);
  static const lightSidebar = Color(0xFFEBE9EC);

  // Code surfaces (dedicated slots — no longer borrowed from the neutral
  // text scale, so the two ladders can move independently).
  static const darkCodeInline = Color(0xFF262628);
  static const lightCodeInline = Color(0xFFDAD8DB);
  static const darkCodeBlock = Color(0xFF0A0A0A);
  static const lightCodeBlock = Color(0xFFF5F3F6);

  // Brand sky accent (--color-brand / --color-accent).
  static const sky400 = Color(0xFF38BDF8);
  static const sky500 = Color(0xFF0EA5E9);
  static const sky600 = Color(0xFF0284C7);
  static const sky50 = Color(0xFFF0F9FF);
  static const sky950 = Color(0xFF082F49);

  /// Light-mode brand accent (2026-11-23 light lift): the sky500 family is
  /// too pale on the #F0EEF1 page. 5.32:1 on white, 4.62:1 on the page —
  /// WCAG AA body text. Dark and OLED keep sky400/sky500/sky600 untouched;
  /// component code reads the [ZInk.accent] family, never this directly.
  static const brandLight = Color(0xFF0066DD);

  /// Light-mode brand accent for text-tier foregrounds on the tile / inset /
  /// brand-tint ladder, where [brandLight] falls short of AA body text
  /// (4.33:1 on #E9E7EA, 3.80:1 on #DBD9DD). 5.96:1 on the tile, 5.23:1 on
  /// the inset, 4.97:1 on a 12% tint over a tile. Read it through
  /// [ZInk.accentText] / [ZInk.accentBrightText].
  static const brandLightDeep = Color(0xFF0052B4);

  // Status.
  static const danger = Color(0xFFFF5C5C); // dark destructive
  static const dangerLight = Color(0xFFE03131); // light destructive
  static const success = Color(0xFF34D399); // emerald-400
  static const warning = Color(0xFFFBBF24); // amber-400

  // Status pill pairs (11-21): opaque containers with a bright foreground
  // (the old dark-mode saturated fill is gone). The running pair feeds
  // [ZInk.pillRunningBg] / [ZInk.pillRunningFg], the success pair feeds
  // [ZInk.pillSuccessContainerBg] / [ZInk.pillSuccessFg].
  static const pillRunningBg = Color(0xFF062A4D);
  static const pillRunningFgDark = Color(0xFF7CC4FF);
  static const pillSuccessContainerBg = Color(0xFF024D13);
  static const pillSuccessFgDark = Color(0xFF94FA8D);

  // Usage panel (desktop/remote entitlement panel, pixel-measured
  // 2026-09-15 — research/reference-panel-spec.md). Panel-only accents:
  // the existing brand/status tokens take different values, so they stay
  // untouched and these are additive. Dark values; read them through the
  // [ZInk.usage*] slots which branch to the light counterparts below
  // (light mode deepens/saturates — design.md §3b).
  static const usageBlue = Color(0xFF4099FF); // --color-usage-chart-1
  static const usageOrange = Color(0xFFFF8A30); // --color-usage-chart-5
  static const usageGreen = Color(0xFF87D9A4); // confirmation-foreground

  // theme-zai-light counterparts (09-19 value table, all direct lifts).
  static const usageBlueLight = Color(0xFF0B7FFF); // --color-usage-chart-1
  static const usageOrangeLight = Color(0xFFE07B00); // --color-usage-chart-5
  static const usageGreenLight = Color(0xFF166B32); // confirmation-foreground

  // Usage-parity charts (10-09, research/design-inputs.md §2). The
  // heatmap level-4 base swaps color instead of deepening the mix; the
  // chart palette's slots 1/4/5 reuse the existing tokens above
  // (chart1 = usageBlue, chart4 = danger, chart5 = usageOrange).
  static const usageHeatmap4Dark = Color(0xFF80BEFF); // --color-usage-heatmap-4 base, zai-dark
  static const usageHeatmap4Light = Color(0xFF0066DD); // zai-light (= ask-foreground)
  static const usageChart2 = Color(0xFF46BF72); // --color-usage-chart-2, zai-dark
  static const usageChart3 = Color(0xFF7B5CE5); // --color-usage-chart-3, zai-dark
  static const usageChart6 = Color(0xFF42C8C8); // --color-usage-chart-6, zai-dark
  static const usageChart2Light = Color(0xFF1E8A3E); // zai-light
  static const usageChart3Light = Color(0xFF9E77ED); // zai-light
  static const usageChart6Light = Color(0xFF0AA7A7); // zai-light
  static const pillRunningBgLight = Color(0xFFD8E2FF);
  static const pillRunningFgLight = Color(0xFF0E448E);
  // Success pill light container pair. [pillSuccessFgLight] stays the
  // confirmation-foreground for [ZInk.successTone]; the container reads the
  // deeper #005313 so the pair stays distinct.
  static const pillSuccessContainerBgLight = Color(0xFFD5E8CF);
  static const pillSuccessContainerFgLight = Color(0xFF005313);
  static const pillSuccessFgLight = Color(0xFF166B32); // confirmation fg

  // Task-group color dot ('purple' group — live-probed desktop palette;
  // the other palette names map onto the brand/status tokens above).
  static const violet400 = Color(0xFFA78BFA);

  // Off-peak queue idle-task pair (official `--color-idle-task` /
  // `--color-idle-task-surface`, @318674634): violet-600 and violet-50,
  // one value per theme (the CSS defines each once, so light and dark
  // share them). oklch(54.1% .281 293.009) / oklch(96.9% .016 293.756)
  // resolved to sRGB.
  static const violet600 = Color(0xFF7F22FE);
  static const violet50 = Color(0xFFF5F3FF);
}

/// Card-list spacing scale (usage / settings screens).
abstract final class ZSpacing {
  /// Gap between adjacent cards in a list. Cards carry no default margin
  /// ([zCardTheme] sets `margin: EdgeInsets.zero`), so the on-screen
  /// separation between two cards equals [cardGap].
  static const double cardGap = 16;

  /// Page edge padding for card-list screens, and the horizontal content
  /// padding inside a bottom sheet.
  static const double screen = 16;

  /// Inner padding of a page card (`ZCard`).
  static const double card = 16;

  /// Whitespace around a centered empty / error / unavailable state.
  static const double emptyState = 32;

  /// Height of every usage-page progress bar (summary, mirror, limit row,
  /// personal-plan column — one shared value; 2026-10-25 fixed at 6).
  static const double progressBar = 6;
}

/// Wide-screen content-column cap for secondary pages (device usage,
/// automations, settings, providers…). Same value as the chat message
/// column's width cap, so every wide surface converges on one reading
/// width instead of stretching cards across a tablet.
const double zContentMaxWidth = 848;

/// Page-body padding for card-list screens: the fixed [ZSpacing.screen]
/// edge plus the horizontal safe-area inset (display cutouts bite in
/// landscape). Portrait on a notch-free device sees inset = 0, i.e. the
/// exact pre-safe-area numbers. Pages whose body uses a different fixed
/// edge pass [top] / [horizontal] to keep their portrait numbers.
///
/// [includeBottomInset] defaults to false so every existing caller keeps its
/// portrait numbers; page frames opt in to add the bottom gesture-bar inset.
EdgeInsets zScreenPadding(
  BuildContext context, {
  double? top,
  double bottom = 0,
  double horizontal = ZSpacing.screen,
  bool includeBottomInset = false,
}) {
  final pad = MediaQuery.paddingOf(context);
  return EdgeInsets.fromLTRB(horizontal + pad.left, top ?? ZSpacing.screen,
      horizontal + pad.right, bottom + (includeBottomInset ? pad.bottom : 0));
}

/// Corner-radius ladder — the only radius values allowed in `lib/ui/`.
/// Eleven ad-hoc literals (3/4/6/7/8/10/12/14/18/20/22) collapse onto these
/// five tiers; every call site spells the tier it means.
abstract final class ZRadius {
  /// Badges, micro chips, small action buttons (composer send/stop).
  static const double mini = 8;

  /// Inputs, embedded blocks (code / diff / kv), icon containers.
  static const double field = 12;

  /// Cards, chat tiles/bubbles, dialogs, swipe trays.
  static const double tile = 16;

  /// Bottom-sheet top corners and dialogs (28, 11-21 lift).
  static const double large = 28;

  /// Capsules (status pills, timeline markers).
  static const double pill = 999;
}

/// Geometry contract for a row inside a card (`ZListRow`): device rows, task
/// rows and other card lists share one inset, one height floor and one gap so
/// the pages stop carrying three different row shapes.
abstract final class ZListRow {
  /// Row inset — the card itself adds no padding around rows.
  static const EdgeInsets padding =
      EdgeInsets.symmetric(horizontal: 12, vertical: 10);

  /// Height floor for a row with a secondary line (title + meta).
  static const double twoLineHeight = 60;

  /// Height floor for a single-line row.
  static const double singleLineHeight = 44;

  /// Gap between two adjacent rows / around the row's highlight block.
  static const double gap = 4;

  /// Leading icon container (square) and the icon inside it.
  static const double leadingSize = 36;
  static const double leadingIcon = 20;

  /// Unread / status dot diameter.
  static const double dot = 8;
}

/// Geometry contract for chat turn blocks (`_ReasoningTile`,
/// `_ToolCallTile`, `_SubagentTile`): one header height, icon size and
/// horizontal inset, one seam between neighbours, one expanded-body inset.
/// Type sizes stay semantic (12 label / 13 summary) — only the box is shared.
abstract final class ZTile {
  /// Gap below each block, so neighbouring blocks never read as glued.
  static const double seam = 12;

  /// Header row height floor (header is taller when its content is).
  static const double headHeight = 38;

  /// Header row horizontal inset.
  static const double headPadding = 12;

  /// Header leading icon.
  static const double iconSize = 16;

  /// Header row inset — see [headPadding].
  static const EdgeInsets head =
      EdgeInsets.symmetric(horizontal: headPadding);

  /// Expanded body inset (same horizontal inset as the header, no top gap —
  /// the header row already carries it).
  static const EdgeInsets body =
      EdgeInsets.fromLTRB(headPadding, 0, headPadding, seam);
}

/// Font family bundled with the app. The three static weights come from the
/// Noto Sans SC variable font, subset to the app character set by
/// `tool/font_subset.py`.
const String zFontFamily = 'NotoSansSC';

/// Fallback chain: the bundled family first (for styles used outside a themed
/// `Text`), then emoji faces, then the platform CJK faces. Without an explicit
/// CJK family the engine picks whatever the host offers — Windows lands on
/// traditional-Chinese / Yu Gothic faces, and ROM CJK fonts fake every
/// intermediate weight.
const List<String> zFontFallback = [
  'NotoSansSC',
  'Segoe UI Emoji',
  'Apple Color Emoji',
  'PingFang SC',
  'Microsoft YaHei',
  'Noto Sans CJK SC',
  'sans-serif',
];

/// Typography scale. Seven tiers replace the twelve ad-hoc sizes that were
/// hardcoded at 300+ call sites; each tier carries the bundled family and the
/// shared [zFontFallback] chain so stray inline styles stay covered.
///
/// Sizes 6 / 9 / 10 map to [caption], 18 to [display], and 16 to [heading] or
/// [title] by context — the per-site decisions live in `implement.jsonl`.
abstract final class ZType {
  /// Screen-level hero numbers and markdown h1.
  static const TextStyle display = TextStyle(
      fontSize: 22,
      fontWeight: FontWeight.w600,
      height: 1.3,
      fontFamily: zFontFamily,
      fontFamilyFallback: zFontFallback);

  /// Page titles, app bar titles, markdown h2, list-row primary text.
  static const TextStyle title = TextStyle(
      fontSize: 19,
      fontWeight: FontWeight.w600,
      height: 1.3,
      fontFamily: zFontFamily,
      fontFamilyFallback: zFontFallback);

  /// Card headers and section headings.
  static const TextStyle heading = TextStyle(
      fontSize: 16,
      fontWeight: FontWeight.w600,
      height: 1.4,
      fontFamily: zFontFamily,
      fontFamilyFallback: zFontFallback);

  /// Emphasised body text (buttons, key/value pairs, inline labels).
  static const TextStyle bodyStrong = TextStyle(
      fontSize: 15,
      fontWeight: FontWeight.w600,
      height: 1.4,
      fontFamily: zFontFamily,
      fontFamilyFallback: zFontFallback);

  /// Default body text.
  static const TextStyle body = TextStyle(
      fontSize: 14,
      fontWeight: FontWeight.w400,
      height: 1.5,
      fontFamily: zFontFamily,
      fontFamilyFallback: zFontFallback);

  /// Secondary text (list subtitles, metadata).
  static const TextStyle sub = TextStyle(
      fontSize: 13,
      fontWeight: FontWeight.w400,
      height: 1.5,
      fontFamily: zFontFamily,
      fontFamilyFallback: zFontFallback);

  /// Timestamps, badges and other supporting text.
  static const TextStyle caption = TextStyle(
      fontSize: 11,
      fontWeight: FontWeight.w400,
      height: 1.4,
      fontFamily: zFontFamily,
      fontFamilyFallback: zFontFallback);
}

/// Motion: one shared-axis-style transition for every pushed page — the
/// incoming page slides in horizontally while the outgoing one drifts left,
/// so pushes never mix the platform's default zoom/fade with a native slide.
const Duration zPageTransition = Duration(milliseconds: 260);
const Duration zPageReverseTransition = Duration(milliseconds: 200);

/// Page route with the horizontal slide-in above. Drop-in replacement for
/// `MaterialPageRoute(builder: ...)`.
///
/// iOS/macOS keep the Material route: the platform transition there is
/// already a horizontal slide, and it carries the interactive edge-swipe back
/// gesture (the gesture detector lives inside CupertinoPageTransitionsBuilder,
/// which a bare [PageRouteBuilder] does not provide).
Route<T> zRoute<T>(WidgetBuilder builder) {
  if (defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.macOS) {
    return MaterialPageRoute<T>(builder: builder);
  }
  return PageRouteBuilder<T>(
    transitionDuration: zPageTransition,
    reverseTransitionDuration: zPageReverseTransition,
    pageBuilder: (context, animation, secondaryAnimation) => builder(context),
    transitionsBuilder: (context, animation, secondaryAnimation, child) {
      final incoming = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic);
      final outgoing = CurvedAnimation(
          parent: secondaryAnimation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic);
      return SlideTransition(
        position: Tween<Offset>(
          begin: Offset.zero,
          end: const Offset(-0.06, 0),
        ).animate(outgoing),
        child: FadeTransition(
          opacity: incoming,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0.08, 0),
              end: Offset.zero,
            ).animate(incoming),
            child: child,
          ),
        ),
      );
    },
  );
}

/// Mobile touch-target floor (≥44×48dp) for icon-only targets that are not a
/// Material button (Material buttons carry it via
/// [MaterialTapTargetSize.padded]). Growing only these boxes leaves the
/// painted icon at its size.
const double zTouchWidth = 44;
const double zTouchHeight = 48;

/// OLED surface variant, carried through [ThemeData.extensions] so widget
/// tests leave no static state behind. The backdrop stays [pureBlack]
/// (`#000000`, OLED pixels off) while every surface slot lifts onto the
/// four-tier ladder (page / card / block / inset). The 2026-11-21 ruling
/// replaces the 11-19 micro-ladder: half-steps could not separate card from
/// block on a pure-black backdrop. Only [buildDarkTheme] assembles the flag,
/// and only when `oled: true`; the light theme and the non-OLED dark theme
/// carry no flag (null = off).
@immutable
class ZOledFlag extends ThemeExtension<ZOledFlag> {
  const ZOledFlag({required this.isPureBlack});

  static const oled = ZOledFlag(isPureBlack: true);

  /// Backdrop / scaffold / image-viewer backdrop — the one value that keeps
  /// OLED pixels off.
  static const pureBlack = Color(0xFF000000);

  // OLED surface ladder: the single definition point for the oled surface
  // steps. Components read them through the [ZInk] slots, never directly.

  /// Card-class surfaces: cards, bubbles, popups, sheet / input fills,
  /// snackbars and `surfaceContainerHighest`.
  static const cardSurface = Color(0xFF191A1C);

  /// Tile-class surfaces nested inside a card.
  static const tileSurface = Color(0xFF252528);

  /// Fourth tier: stateless pills and press tints on tile surfaces.
  static const insetSurface = Color(0xFF333335);

  /// Dual-pane sidebar.
  static const sidebarSurface = Color(0xFF0E0E10);

  /// Inline-code pill.
  static const codeInlineSurface = Color(0xFF161618);

  /// Fenced code block.
  static const codeBlockSurface = Color(0xFF101012);

  final bool isPureBlack;

  /// True when the ambient theme is the OLED variant. Pages that are
  /// deliberately theme-independent (the image viewer keeps a near-black
  /// backdrop in light mode too) read this instead of the surface slots.
  static bool isActive(BuildContext c) =>
      Theme.of(c).extension<ZOledFlag>()?.isPureBlack ?? false;

  @override
  ZOledFlag copyWith({bool? isPureBlack}) =>
      ZOledFlag(isPureBlack: isPureBlack ?? this.isPureBlack);

  @override
  ZOledFlag lerp(ThemeExtension<ZOledFlag>? other, double t) {
    if (other is! ZOledFlag) return this;
    return t < 0.5 ? this : other;
  }
}

/// Theme-aware text colors for the foreground tokens.
class ZInk {
  ZInk._();

  static Color solid(BuildContext c) =>
      _dark(c) ? ZColors.neutral200 : ZColors.neutral700;
  static Color soft(BuildContext c) =>
      _dark(c) ? ZColors.neutral300 : ZColors.neutral600;
  static Color muted(BuildContext c) =>
      _dark(c) ? ZColors.neutral400 : ZColors.neutral500;
  static Color faint(BuildContext c) => _dark(c)
      ? ZColors.neutral200.withValues(alpha: 0.60)
      : ZColors.neutral700.withValues(alpha: 0.60);
  static Color ghost(BuildContext c) => _dark(c)
      ? ZColors.neutral200.withValues(alpha: 0.30)
      : ZColors.neutral700.withValues(alpha: 0.40);

  /// Sub-surface tone (tiles inside a card: reasoning, tool calls, queue).
  static Color tile(BuildContext c) => _surface(c, ZColors.darkSecondary,
      ZColors.lightSecondary, ZOledFlag.tileSurface);

  /// 1px hairline for functional strokes only (2026-11-21: decorative
  /// borders on filled containers are gone). Table grids, the
  /// jump-to-bottom ring, swipe-tray seams, sidebar buttons, bottom tab
  /// rules, chart ticks, heatmap grid lines and selection/drag outlines
  /// still read it.
  static Color hairline(BuildContext c) => _dark(c)
      ? const Color(0x14FFFFFF)
      : const Color(0x140D0D0D);

  /// Divider line (FlClash-measured 14%: onSurface in dark, the border base
  /// in light). Single-edge separators and explicit [Divider] colors read
  /// this instead of [hairline]; [buildDarkTheme] / [buildLightTheme] carry
  /// the same values in [DividerThemeData].
  static const dividerDark = Color(0x24E5E5E5);
  static const dividerLight = Color(0x240D0D0D);
  static Color divider(BuildContext c) => _dark(c) ? dividerDark : dividerLight;

  /// Fourth surface tier: stateless pills and press tints on tile
  /// surfaces.
  static Color inset(BuildContext c) => _surface(
      c, ZColors.darkInset, ZColors.lightInset, ZOledFlag.insetSurface);

  /// Official `--color-card-border` (= `--color-border`, @319025183). Cards
  /// no longer draw it (2026-11-21 no-stroke ruling); it survives where a
  /// filled container needs a semantic boundary: the light user bubble (D4 —
  /// a hairline at 8% left too little separation from the #F0EEF1 page), the
  /// inline edit card and the off-peak hint.
  static Color cardBorder(BuildContext c) => _dark(c)
      ? const Color(0x1AFFFFFF)
      : const Color(0x1A0D0D0D);

  /// Inline-code pill background (assistant markdown `code`).
  static Color codeInlineBg(BuildContext c) => _surface(c,
      ZColors.darkCodeInline, ZColors.lightCodeInline, ZOledFlag.codeInlineSurface);

  /// Fenced code-block background.
  static Color codeBlockBg(BuildContext c) => _surface(c, ZColors.darkCodeBlock,
      ZColors.lightCodeBlock, ZOledFlag.codeBlockSurface);

  static Color codeText(BuildContext c) =>
      _dark(c) ? ZColors.neutral200 : ZColors.neutral700;

  /// Card / panel surface (composer, slash popup, user bubble) — the
  /// `--color-card` pair; collects every former direct
  /// `ZColors.darkCard`/`lightCard` reference.
  static Color card(BuildContext c) => _surface(
      c, ZColors.darkCard, ZColors.lightCard, ZOledFlag.cardSurface);

  /// Dual-pane left column (task list sidebar). OLED lifts it to the sidebar
  /// ladder step; the light value stays [ZColors.lightSidebar] (the
  /// sidebar's own #EBE9EC, not the #F0EEF1 page background).
  static Color sidebar(BuildContext c) => _surface(
      c, ZColors.darkSidebar, ZColors.lightSidebar, ZOledFlag.sidebarSurface);

  /// Progress-bar track, quota-bar strength — the sidebar quota
  /// rows draw the track as a semi-transparent overlay (`bg-surface-hover`:
  /// 10% white / 5% black), never an opaque fill.
  static Color barTrack(BuildContext c) =>
      _dark(c) ? const Color(0x1AFFFFFF) : const Color(0x0D0D0D0D);

  /// Context-bar track — the lighter `bg-surface` strength
  /// (5% white / 3% black) the chat context capacity bar uses.
  static Color barTrackSoft(BuildContext c) =>
      _dark(c) ? const Color(0x0DFFFFFF) : const Color(0x080D0D0D);

  /// Destructive tone (`--color-terminal-red` pair; the light value is the
  /// former [ZColors.dangerLight] — the two tokens are one now).
  static Color dangerTone(BuildContext c) =>
      _dark(c) ? ZColors.danger : ZColors.dangerLight;

  /// Success tone (`--color-success` foreground family): light reuses the
  /// measured confirmation foreground — the bright dark-mode
  /// emerald ([ZColors.success]) is unreadable as 11-12px text on light
  /// surfaces (~1.5:1).
  static Color successTone(BuildContext c) =>
      _dark(c) ? ZColors.success : ZColors.pillSuccessFgLight;

  /// Warning tone (amber foreground family): light lifts the literal
  /// `--color-warning` from the theme-zai-light bundle — the
  /// same value light mode also
  /// uses for `--color-usage-chart-5`, so [ZColors.usageOrangeLight] is
  /// reused instead of a duplicate constant.
  static Color warningTone(BuildContext c) =>
      _dark(c) ? ZColors.warning : ZColors.usageOrangeLight;

  /// Usage accents (chart-1/5 + confirmation-foreground): light
  /// mode deepens and saturates, so these branch (design.md §3b).
  static Color usageBlue(BuildContext c) =>
      _dark(c) ? ZColors.usageBlue : ZColors.usageBlueLight;
  static Color usageOrange(BuildContext c) =>
      _dark(c) ? ZColors.usageOrange : ZColors.usageOrangeLight;
  static Color usageGreen(BuildContext c) =>
      _dark(c) ? ZColors.usageGreen : ZColors.usageGreenLight;

  /// Token-activity heatmap intensity ladder (levels 0-4). Official
  /// `--color-usage-heatmap-{0..4}` = `color-mix(in oklab, BASE X%, surface)`
  /// (design-inputs.md §2.1: dark base #4099ff at 0/24/42/62%, light base
  /// #0b7fff at 0/18/36/58%); rendered here as the base color at alpha X
  /// over the card surface — the same overlay discipline as [barTrack].
  /// Level 4 swaps the base (brighter blue dark, deeper blue light).
  static Color usageHeatmap(BuildContext c, int level) {
    final dark = _dark(c);
    final i = level.clamp(0, 4);
    const alphasDark = [0.0, 0.24, 0.42, 0.62, 0.78];
    const alphasLight = [0.0, 0.18, 0.36, 0.58, 0.82];
    final base = switch (i) {
      4 => dark ? ZColors.usageHeatmap4Dark : ZColors.usageHeatmap4Light,
      _ => dark ? ZColors.usageBlue : ZColors.usageBlueLight,
    };
    return base.withValues(alpha: dark ? alphasDark[i] : alphasLight[i]);
  }

  /// `--color-usage-chart-{1..6}` series palette for the trend curve and
  /// model ring (design-inputs.md §2.3, [index] 0-5). Light deepens;
  /// slots 1/4/5 alias the existing brand/usage tokens.
  static Color usageChart(BuildContext c, int index) {
    final dark = _dark(c);
    const darks = [
      ZColors.usageBlue,
      ZColors.usageChart2,
      ZColors.usageChart3,
      ZColors.danger,
      ZColors.usageOrange,
      ZColors.usageChart6,
    ];
    const lights = [
      ZColors.usageBlueLight,
      ZColors.usageChart2Light,
      ZColors.usageChart3Light,
      ZColors.dangerLight,
      ZColors.usageOrangeLight,
      ZColors.usageChart6Light,
    ];
    return dark ? darks[index % 6] : lights[index % 6];
  }

  /// Status-pill surfaces (solid [PhasePill] and the online marker).
  static Color pillRunningBg(BuildContext c) =>
      _dark(c) ? ZColors.pillRunningBg : ZColors.pillRunningBgLight;

  /// Running-pill text: the bright #7CC4FF on the dark container, the
  /// deep accent on the light container (2026-11-21 pair).
  static Color pillRunningFg(BuildContext c) =>
      _dark(c) ? ZColors.pillRunningFgDark : ZColors.pillRunningFgLight;

  /// Completed-pill container (deep green dark / pale green light).
  static Color pillSuccessContainerBg(BuildContext c) => _dark(c)
      ? ZColors.pillSuccessContainerBg
      : ZColors.pillSuccessContainerBgLight;

  /// Completed-pill text: bright mint on the dark container, the deep
  /// confirmation green on the light container.
  static Color pillSuccessFg(BuildContext c) => _dark(c)
      ? ZColors.pillSuccessFgDark
      : ZColors.pillSuccessContainerFgLight;

  // Brand accent family (2026-11-23 light lift): dark keeps the historical
  // sky values pixel-identical, light collapses all three families onto
  // [ZColors.brandLight]. Read brand accents through these slots — the
  // color guard (tool/ui_color_guard.py) rejects direct sky tokens.

  /// Original sky500 family: text, icons, links, switch tracks, slider
  /// rails, progress fills, button fills and input focus rings.
  static Color accent(BuildContext c) =>
      _dark(c) ? ZColors.sky500 : ZColors.brandLight;

  /// Original sky400 family: bright status glyphs and dots.
  static Color accentBright(BuildContext c) =>
      _dark(c) ? ZColors.sky400 : ZColors.brandLight;

  /// Original sky600 family: deep accents (the pre-lift light link tone).
  static Color accentDeep(BuildContext c) =>
      _dark(c) ? ZColors.sky600 : ZColors.brandLight;

  /// Original sky500 family for text-tier foregrounds on the tile / inset /
  /// brand-tint ladder: light deepens to [ZColors.brandLightDeep] so 11-14px
  /// text keeps AA (4.33:1 with [accent] on the tile is short). Ordinary
  /// page / card text keeps [accent].
  static Color accentText(BuildContext c) =>
      _dark(c) ? ZColors.sky500 : ZColors.brandLightDeep;

  /// Original sky400 family for text-tier foregrounds on the tile / inset /
  /// brand-tint ladder (same contract as [accentText]).
  static Color accentBrightText(BuildContext c) =>
      _dark(c) ? ZColors.sky400 : ZColors.brandLightDeep;

  /// [accent] at an explicit alpha: tinted fills, foregrounds and borders.
  /// The alpha is required so each call site keeps its own strength.
  static Color accentSoft(BuildContext c, {required double alpha}) =>
      accent(c).withValues(alpha: alpha);

  /// [accentBright] at an explicit alpha (same contract as [accentSoft]).
  static Color accentBrightSoft(BuildContext c, {required double alpha}) =>
      accentBright(c).withValues(alpha: alpha);

  /// Neutral glyph tone (slash popup icons): foreground family.
  static Color iconNeutral(BuildContext c) =>
      _dark(c) ? ZColors.neutral300 : ZColors.neutral500;

  /// The single brightness read, exposed for the rare per-mode structural
  /// choice a color slot cannot express (overlay base color, border on/off).
  static bool isDark(BuildContext c) => _dark(c);

  static bool _dark(BuildContext c) =>
      Theme.of(c).brightness == Brightness.dark;

  /// Surface slot resolver: dark mode returns [dark]; the OLED variant swaps
  /// in the slot's [ZOledFlag] ladder step. Light mode never carries
  /// the flag. Functional layers (hairline / cardBorder / barTrack) and text
  /// slots bypass this on purpose — they must stay visible on a black
  /// backdrop.
  static Color _surface(BuildContext c, Color dark, Color light, Color oled) {
    if (!_dark(c)) return light;
    return ZOledFlag.isActive(c) ? oled : dark;
  }
}

/// Light/dark mode, persisted. Defaults to dark like the page.
class ThemeController extends ChangeNotifier {
  static const _key = 'zgo_theme_mode';
  static const _oledKey = 'zgo_oled_black';
  ThemeMode _mode = ThemeMode.dark;
  ThemeMode get mode => _mode;

  /// OLED pure-black surfaces in dark mode (user opt-in, persisted).
  bool _oledBlack = false;
  bool get oledBlack => _oledBlack;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _oledBlack = prefs.getBool(_oledKey) ?? false;
    switch (prefs.getString(_key)) {
      case 'light':
        _mode = ThemeMode.light;
        break;
      case 'system':
        _mode = ThemeMode.system;
        break;
      default:
        _mode = ThemeMode.dark;
    }
    notifyListeners();
  }

  Future<void> setMode(ThemeMode mode) async {
    _mode = mode;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, switch (mode) {
      ThemeMode.light => 'light',
      ThemeMode.system => 'system',
      _ => 'dark',
    });
  }

  Future<void> setOledBlack(bool value) async {
    _oledBlack = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_oledKey, value);
  }

  void cycle() {
    setMode(switch (_mode) {
      ThemeMode.dark => ThemeMode.light,
      ThemeMode.light => ThemeMode.system,
      ThemeMode.system => ThemeMode.dark,
    });
  }
}

/// Builds the app's dark theme. [oled] keeps the backdrop at `#000000`
/// (all pixels off on OLED panels) and lifts surfaces onto the
/// [ZOledFlag] four-tier ladder so cards / tiles / the sidebar stay readable
/// against it (2026-11-21 ruling, replacing the 11-19 micro-ladder); text,
/// borders, tracks and status pills keep their normal dark values. The flag
/// rides [ThemeData.extensions] so [ZInk] slots follow widget-tree scope.
ThemeData buildDarkTheme({bool oled = false}) {
  final scheme = ColorScheme.dark(
    primary: ZColors.neutral50,
    onPrimary: ZColors.neutral950,
    secondary: ZColors.darkSecondary,
    onSecondary: ZColors.neutral50,
    surface: oled ? ZOledFlag.pureBlack : ZColors.darkBackground,
    onSurface: ZColors.neutral200,
    error: ZColors.danger,
    onError: ZColors.neutral950,
    surfaceContainerHighest:
        oled ? ZOledFlag.cardSurface : ZColors.darkCard,
    outline: const Color(0x1AFFFFFF),
  );
  return _base(
      scheme,
      oled ? ZOledFlag.pureBlack : ZColors.darkBackground,
      oled ? ZOledFlag.cardSurface : ZColors.darkCard,
      const Color(0x1AFFFFFF),
      ZColors.neutral200,
      oled: oled);
}

ThemeData buildLightTheme() {
  const scheme = ColorScheme.light(
    primary: ZColors.neutral950,
    onPrimary: ZColors.neutral50,
    secondary: ZColors.lightSecondary,
    onSecondary: ZColors.neutral950,
    surface: ZColors.lightBackground,
    onSurface: ZColors.neutral700,
    error: ZColors.dangerLight,
    onError: ZColors.neutral50,
    surfaceContainerHighest: ZColors.lightCard,
    outline: Color(0x1A0D0D0D),
  );
  return _base(scheme, ZColors.lightBackground, ZColors.lightCard,
      const Color(0x1A0D0D0D), ZColors.neutral700);
}

ThemeData _base(ColorScheme scheme, Color background, Color card,
    Color border, Color foreground, {bool oled = false}) {
  // Brand fill for the context-free components below (focus ring, FAB,
  // slider rail, switch track): dark keeps the historical sky500, light
  // uses the 11-23 brand blue. Same branch as [ZInk.accent].
  final brandFill = scheme.brightness == Brightness.dark
      ? ZColors.sky500
      : ZColors.brandLight;
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: background,
    extensions: oled
        ? const <ThemeExtension<dynamic>>[ZOledFlag.oled]
        : null,
    fontFamily: zFontFamily,
    fontFamilyFallback: zFontFallback,
    // iOS/macOS default to shrinkWrap, which would leave Material buttons
    // below the ≥44×48dp touch-target floor; padded keeps every button at
    // kMinInteractiveDimension on all platforms.
    materialTapTargetSize: MaterialTapTargetSize.padded,
    splashFactory: InkSparkle.splashFactory,
    appBarTheme: AppBarTheme(
      backgroundColor: background,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      centerTitle: false,
      titleTextStyle: ZType.title.copyWith(color: foreground),
      iconTheme: IconThemeData(color: foreground),
    ),
    // card/dialog visuals ride the CardTheme/DialogTheme widgets in
    // ZGoApp.builder — the ThemeData param type differs across SDKs
    // (CardTheme vs CardThemeData), the widget form does not.
    // List dividers: FlClash's measured 14% strength with 14dp end insets.
    // With card strokes gone (2026-11-21) this is the only structural line,
    // and the insets keep it reading light.
    dividerTheme: DividerThemeData(
      color: scheme.brightness == Brightness.dark
          ? ZInk.dividerDark
          : ZInk.dividerLight,
      thickness: 1,
      space: 1,
      indent: 14,
      endIndent: 14,
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: card,
      shape: const RoundedRectangleBorder(
        borderRadius:
            BorderRadius.vertical(top: Radius.circular(ZRadius.large)),
      ),
    ),
    // OLED snackbars use the card ladder step instead of the default
    // light-gray primary fill, which would glow; the text flips to the
    // light onSurface ink instead of onPrimary's near-black.
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: oled ? card : scheme.primary,
      contentTextStyle: TextStyle(color: oled ? foreground : scheme.onPrimary),
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(ZRadius.field)),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: card,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ZRadius.field),
        side: BorderSide(color: border),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: card,
      hintStyle: TextStyle(color: foreground.withValues(alpha: 0.4)),
      contentPadding:
          const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(ZRadius.field),
          borderSide: BorderSide(color: border)),
      enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(ZRadius.field),
          borderSide: BorderSide(color: border)),
      focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(ZRadius.field),
          borderSide: BorderSide(color: brandFill)),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: scheme.primary,
        foregroundColor: scheme.onPrimary,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(ZRadius.field)),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        textStyle: ZType.bodyStrong.copyWith(fontWeight: FontWeight.w500),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: foreground,
        textStyle: ZType.bodyStrong.copyWith(fontWeight: FontWeight.w500),
      ),
    ),
    listTileTheme: ListTileThemeData(
      textColor: foreground,
      iconColor: foreground,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(ZRadius.field)),
    ),
    // Unified TabBar (search page, off-peak settings/history): selected
    // label is the solid ink at bodyStrong, unselected rides the secondary
    // tone at body, the indicator hugs the label and the Material divider is
    // gone. The unselected light tone is neutral600 (the [ZInk.soft] value,
    // 6.8:1 on the page background) instead of neutral500 (4.1:1 — below AA
    // for 15sp text); dark keeps neutral400 (7.4:1). _base() has no
    // BuildContext, so the light branch takes the [ZInk.soft] value and the
    // dark branch the [ZInk.muted] value.
    tabBarTheme: TabBarThemeData(
      labelColor: foreground,
      unselectedLabelColor: scheme.brightness == Brightness.dark
          ? ZColors.neutral400
          : ZColors.neutral600,
      labelStyle: ZType.bodyStrong,
      unselectedLabelStyle: ZType.body,
      indicatorColor: brandFill,
      indicatorSize: TabBarIndicatorSize.label,
      dividerColor: Colors.transparent,
      dividerHeight: 0,
    ),
    // The four add-FABs (devices / providers / off-peak / scheduled, all
    // "add" primary actions): the scheme leaves primaryContainer unset, so
    // the M3 default falls back to the text-color primary (white-on-white
    // inversion). Brand sky fill + white glyph, the same pairing as the
    // device-card running badge.
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: brandFill,
      foregroundColor: Colors.white,
    ),
    // Settings sliders (quota threshold / expiry leads) sit bare on the
    // page background: the M3 default inactive track (the card color) is
    // invisible there. Active track + thumb ride the mode's brand accent;
    // the inactive track takes the [ZInk.ghost] of this mode (α .30 dark /
    // .40 light — mirrored because _base() has no BuildContext).
    // trackHeight stays on the SDK default (4).
    sliderTheme: SliderThemeData(
      activeTrackColor: brandFill,
      thumbColor: brandFill,
      inactiveTrackColor: foreground.withValues(
          alpha: scheme.brightness == Brightness.dark ? 0.30 : 0.40),
      // Drag bubble rides the same accent as the active track (M3 default
      // would fall back to the neutral text primary, clashing with the rail).
      valueIndicatorColor: brandFill,
      valueIndicatorTextStyle: const TextStyle(color: Colors.white),
    ),
    // Provider-settings page switches (enable provider / disable model):
    // active track rides the mode's brand accent, inactive track stays on
    // the hairline border tone; thumbs neutral in both states.
    switchTheme: SwitchThemeData(
      trackColor: WidgetStateProperty.resolveWith((states) => states
              .contains(WidgetState.selected)
          ? brandFill
          : border),
      thumbColor: WidgetStateProperty.resolveWith((states) => states
              .contains(WidgetState.selected)
          ? ZColors.neutral50
          : foreground.withValues(alpha: 0.7)),
      trackOutlineColor: WidgetStateProperty.resolveWith((states) =>
          states.contains(WidgetState.selected)
              ? Colors.transparent
              : border),
    ),
  );
}


/// Card visuals for [ZGoApp]'s builder-wrapped CardTheme widget
/// (stable across SDKs, unlike ThemeData.cardTheme's param type). [oled]
/// lifts the fill to the card ladder step.
///
/// 2026-11-21: the 1px stroke is gone — hierarchy comes from the four-tier
/// fill ladder. Light mode keeps a hair of separation with one Material
/// shadow layer; dark and OLED stay elevation 0.
CardThemeData zCardTheme(Brightness brightness, {bool oled = false}) {
  final dark = brightness == Brightness.dark;
  final color = dark && oled
      ? ZOledFlag.cardSurface
      : dark
          ? ZColors.darkCard
          : ZColors.lightCard;
  return CardThemeData(
    color: color,
    elevation: dark ? 0 : 1,
    shadowColor: dark ? Colors.transparent : const Color(0x0F000000),
    surfaceTintColor: Colors.transparent,
    margin: EdgeInsets.zero,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(ZRadius.tile),
    ),
  );
}

/// Dialog visuals for the builder-wrapped DialogTheme widget.
DialogThemeData zDialogTheme(Brightness brightness, {bool oled = false}) {
  final dark = brightness == Brightness.dark;
  return DialogThemeData(
    backgroundColor: dark && oled
        ? ZOledFlag.cardSurface
        : (dark ? ZColors.darkCard : ZColors.lightCard),
    shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ZRadius.large)),
  );
}
