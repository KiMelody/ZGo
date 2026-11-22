import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../theme.dart';

/// Delayed press-highlight state shared by the three pressable widgets.
///
/// The colour is the entire feedback: the default Material ink is silenced
/// (no sparkle, no whole-surface overlay). Inside a scrollable that can
/// still travel the tint arms only after [delay] so a scroll start never
/// flashes a whole list; at a scroll boundary — or with no scrollable at
/// all — it arms immediately. Reduced motion skips the delay and collapses
/// the fades.
///
/// The state machine listens to raw pointer events rather than
/// `InkWell.onHighlightChanged`: inside a scrollable the tap recognizer only
/// reports a tap-down after its 100ms press deadline, which would stack on
/// top of [delay] and push the first paint to ~220ms.
mixin _ZPressState<T extends StatefulWidget> on State<T> {
  static const Duration delay = Duration(milliseconds: 120);

  bool _lit = false;
  bool _armed = false;
  Timer? _timer;
  int? _pointer;
  Offset _origin = Offset.zero;
  bool _abandoned = false;

  /// False when the row/card has no tap or long-press handler.
  bool get pressEnabled;

  bool get _reduceMotion =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  Duration get enterDuration => _reduceMotion
      ? Duration.zero
      : const Duration(milliseconds: 200);

  Duration get exitDuration => _reduceMotion
      ? Duration.zero
      : const Duration(milliseconds: 250);

  Duration get scaleDuration => _reduceMotion
      ? Duration.zero
      : const Duration(milliseconds: 160);

  /// Whether the tint has to wait for [delay] before it may light up.
  bool get _shouldDelay {
    if (_reduceMotion) return false;
    final scrollable = Scrollable.maybeOf(context);
    if (scrollable == null) return false;
    final position = scrollable.position;
    return position.physics.shouldAcceptUserOffset(position);
  }

  void pressBegan() {
    if (!mounted) return;
    if (_lit || _armed) return;
    if (!_shouldDelay) {
      setState(() => _lit = true);
      return;
    }
    _armed = true;
    _timer?.cancel();
    _timer = Timer(delay, () {
      if (!mounted || !_armed) return;
      _armed = false;
      setState(() => _lit = true);
    });
  }

  void pressEnded() {
    _armed = false;
    _timer?.cancel();
    _timer = null;
    // A gesture can outlive the widget (long press -> modal sheet removes
    // the row): the release still reaches this listener.
    if (!mounted) return;
    if (_lit) setState(() => _lit = false);
  }

  void handlePointerDown(PointerDownEvent event) {
    if (!pressEnabled) return;
    if (event.kind == PointerDeviceKind.mouse &&
        event.buttons != kPrimaryButton) {
      return;
    }
    if (_pointer != null) return;
    _pointer = event.pointer;
    _origin = event.position;
    _abandoned = false;
    pressBegan();
  }

  void handlePointerMove(PointerMoveEvent event) {
    if (_pointer != event.pointer || _abandoned) return;
    // A drag out of the slop belongs to the scroll view / selection / drag
    // listener: drop the tint and stay dropped until the pointer lifts.
    if ((event.position - _origin).distance > kTouchSlop) {
      _abandoned = true;
      pressEnded();
    }
  }

  void handlePointerUp(PointerEvent event) {
    if (_pointer != event.pointer) return;
    _pointer = null;
    pressEnded();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}

/// The self-painted tint layer: transparent -> [color] on press.
///
/// The tint carries the press colour's own RGB at alpha 0 when idle, so the
/// in-between frames blend monotonically over the host surface instead of
/// dipping below it.
class _ZPressTint extends StatelessWidget {
  const _ZPressTint({
    required this.lit,
    required this.color,
    required this.borderRadius,
    required this.duration,
    required this.child,
  });

  final bool lit;
  final Color color;
  final BorderRadius borderRadius;
  final Duration duration;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: duration,
      curve: Curves.ease,
      decoration: BoxDecoration(
        color: lit ? color : color.withValues(alpha: 0),
        borderRadius: borderRadius,
      ),
      child: child,
    );
  }
}

/// Overlay for the internal [InkWell]: pressed / hovered are transparent
/// (the tint paints itself) while keyboard focus keeps the theme focus tone.
WidgetStateProperty<Color?> _pressOverlay(BuildContext context) {
  return WidgetStateProperty.resolveWith<Color?>((states) {
    if (states.contains(WidgetState.pressed)) return Colors.transparent;
    if (states.contains(WidgetState.hovered)) return Colors.transparent;
    if (states.contains(WidgetState.focused)) {
      return Theme.of(context).focusColor;
    }
    return null;
  });
}

/// A whole card that lights its surface on press.
///
/// Builds the [Card] itself (theme shape / color / elevation) and puts the
/// press tint between the card fill and the content, so the tint never
/// covers the child and stays inside the card's rounded clip. The card also
/// scales to 0.99 while pressed unless [scale] is false — swipe trays and
/// reorderable cards keep their own transforms, so they opt out.
class ZPressableCard extends StatefulWidget {
  /// Card content (the [Card] wrapper is this widget's job).
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// Whether the card shrinks while pressed (false inside swipe trays and
  /// for long-press reorder cards).
  final bool scale;

  /// Card clip; defaults to [Clip.antiAlias], the pinned card may pass
  /// [Clip.hardEdge].
  final Clip clipBehavior;

  /// Press surface colour; defaults to [ZInk.tile] (the next ladder step
  /// above the card face).
  final Color Function(BuildContext)? pressColor;

  const ZPressableCard({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.scale = true,
    this.clipBehavior = Clip.antiAlias,
    this.pressColor,
  });

  @override
  State<ZPressableCard> createState() => _ZPressableCardState();
}

class _ZPressableCardState extends State<ZPressableCard>
    with _ZPressState<ZPressableCard> {
  static const BorderRadius _radius =
      BorderRadius.all(Radius.circular(ZRadius.tile));

  @override
  bool get pressEnabled => widget.onTap != null || widget.onLongPress != null;

  @override
  Widget build(BuildContext context) {
    final pressColor = (widget.pressColor ?? ZInk.tile)(context);
    return AnimatedScale(
      scale: widget.scale && _lit ? 0.99 : 1,
      duration: scaleDuration,
      curve: Curves.ease,
      child: Card(
        clipBehavior: widget.clipBehavior,
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: handlePointerDown,
          onPointerMove: handlePointerMove,
          onPointerUp: handlePointerUp,
          onPointerCancel: handlePointerUp,
          child: _ZPressTint(
            lit: _lit,
            color: pressColor,
            borderRadius: _radius,
            duration: _lit ? enterDuration : exitDuration,
            child: InkWell(
              onTap: widget.onTap,
              onLongPress: widget.onLongPress,
              splashFactory: NoSplash.splashFactory,
              highlightColor: Colors.transparent,
              hoverColor: Colors.transparent,
              overlayColor: _pressOverlay(context),
              child: widget.child,
            ),
          ),
        ),
      ),
    );
  }
}

/// A tappable row inside an existing card / Material.
///
/// Only the tint changes: no scale, no Material of its own. [borderRadius]
/// rounds the tint (default [ZRadius.field]); the host card provides the
/// background the tint blends into.
class ZPressRow extends StatefulWidget {
  /// Row content (already inside a Card / Material).
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// Corner radius of the tint layer.
  final BorderRadius borderRadius;

  /// Press surface colour; defaults to [ZInk.tile] (card host) — pass
  /// [ZInk.inset] on tile-filled hosts.
  final Color Function(BuildContext)? pressColor;

  const ZPressRow({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.borderRadius =
        const BorderRadius.all(Radius.circular(ZRadius.field)),
    this.pressColor,
  });

  @override
  State<ZPressRow> createState() => _ZPressRowState();
}

class _ZPressRowState extends State<ZPressRow> with _ZPressState<ZPressRow> {
  @override
  bool get pressEnabled => widget.onTap != null || widget.onLongPress != null;

  @override
  Widget build(BuildContext context) {
    final pressColor = (widget.pressColor ?? ZInk.tile)(context);
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: handlePointerDown,
      onPointerMove: handlePointerMove,
      onPointerUp: handlePointerUp,
      onPointerCancel: handlePointerUp,
      child: Stack(
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: _ZPressTint(
                lit: _lit,
                color: pressColor,
                borderRadius: widget.borderRadius,
                duration: _lit ? enterDuration : exitDuration,
                child: const SizedBox.expand(),
              ),
            ),
          ),
          InkWell(
            borderRadius: widget.borderRadius,
            onTap: widget.onTap,
            onLongPress: widget.onLongPress,
            splashFactory: NoSplash.splashFactory,
            highlightColor: Colors.transparent,
            hoverColor: Colors.transparent,
            overlayColor: _pressOverlay(context),
            child: widget.child,
          ),
        ],
      ),
    );
  }
}

/// Press tint for a tile that owns its internal [InkWell] / ExpansionTile.
///
/// The wrapped tile keeps its own tap handling; this widget only drives the
/// shared delayed state from raw pointer events and suppresses the inner
/// ripple (splash factory / splash / highlight) while leaving the ambient
/// focus colour untouched. Place it *inside* the tile's filled Material /
/// Container so the tint sits above the fill and below the content.
class ZPressHighlight extends StatefulWidget {
  /// The tile's tappable content (its own InkWell stays in charge).
  final Widget child;

  /// Corner radius of the tint layer.
  final BorderRadius borderRadius;

  /// Press surface colour; tiles on a block surface pass [ZInk.inset].
  final Color Function(BuildContext)? pressColor;

  /// False when the inner tile has no tap handler (disabled rows keep their
  /// surface unchanged); defaults to true.
  final bool enabled;

  const ZPressHighlight({
    super.key,
    required this.child,
    this.borderRadius =
        const BorderRadius.all(Radius.circular(ZRadius.tile)),
    this.pressColor,
    this.enabled = true,
  });

  @override
  State<ZPressHighlight> createState() => _ZPressHighlightState();
}

class _ZPressHighlightState extends State<ZPressHighlight>
    with _ZPressState<ZPressHighlight> {
  @override
  bool get pressEnabled => widget.enabled;

  @override
  Widget build(BuildContext context) {
    final pressColor = (widget.pressColor ?? ZInk.tile)(context);
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: handlePointerDown,
      onPointerMove: handlePointerMove,
      onPointerUp: handlePointerUp,
      onPointerCancel: handlePointerUp,
      child: _ZPressTint(
        lit: _lit,
        color: pressColor,
        borderRadius: widget.borderRadius,
        duration: _lit ? enterDuration : exitDuration,
        child: Theme(
          data: Theme.of(context).copyWith(
            splashFactory: NoSplash.splashFactory,
            splashColor: Colors.transparent,
            highlightColor: Colors.transparent,
          ),
          child: widget.child,
        ),
      ),
    );
  }
}
