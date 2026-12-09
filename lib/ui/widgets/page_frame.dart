import 'package:flutter/material.dart';

import '../theme.dart';

/// Shared page skeleton for secondary pages: AppBar, optional description /
/// device context, an optional header slot (search bar or TabBar) and the
/// 848-wide centered content column with the shared bottom safe-area padding.
///
/// The content column owns the page's horizontal safe-area padding;
/// [description] and [deviceBar] sit inside it so a page-level device bar
/// lines up with the group cards below. [header] sits outside the page
/// padding, so search bars / TabBars keep their own insets.
///
/// [SafeArea] already adds the left/right insets and removes them from the
/// subtree's MediaQuery, so every `zScreenPadding` call below runs on a
/// context inside the [SafeArea] (the [Builder]); reading the insets above it
/// would add them twice.
class ZPageFrame extends StatelessWidget {
  const ZPageFrame({
    super.key,
    this.appBar,
    this.header,
    this.description,
    this.deviceBar,
    this.floatingActionButton,
    required this.child,
  });

  /// Page AppBar; when null the frame owns the top safe area.
  final PreferredSizeWidget? appBar;

  /// Header above the content but outside the page horizontal padding
  /// (search bar + TabBar, off-peak TabBar).
  final Widget? header;

  /// Explanatory subtitle below the AppBar (never inside it).
  final Widget? description;

  /// Page-level device context bar; aligned with the group cards below.
  final Widget? deviceBar;

  final Widget? floatingActionButton;

  /// Page body: usually a scroll view, a TabBarView or a full-page status.
  final Widget child;

  /// Top gap of the description and device context slots.
  static const double slotTopPadding = 8;

  /// Top padding of the content area; the group label's own 20 top gap adds
  /// to this, giving the design's 28 first-group offset.
  static const double contentTopPadding = 8;

  /// Page bottom padding without a FAB.
  static const double bodyBottomPadding = 24;

  /// Page bottom padding with a FAB (the FAB floats above it).
  static const double fabBodyBottomPadding = 96;

  @override
  Widget build(BuildContext context) {
    final hasFab = floatingActionButton != null;
    return Scaffold(
      appBar: appBar,
      floatingActionButton: floatingActionButton,
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: zContentMaxWidth),
          child: SafeArea(
            top: appBar == null,
            bottom: false,
            child: Builder(
              builder: (context) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (description != null)
                    Padding(
                      padding: zScreenPadding(context, top: slotTopPadding),
                      child: description,
                    ),
                  if (deviceBar != null)
                    Padding(
                      padding: zScreenPadding(context, top: slotTopPadding),
                      child: deviceBar,
                    ),
                  if (header != null) header!,
                  Expanded(
                    child: Padding(
                      padding: zScreenPadding(
                        context,
                        top: contentTopPadding,
                        bottom: hasFab
                            ? fabBodyBottomPadding
                            : bodyBottomPadding,
                        includeBottomInset: true,
                      ),
                      child: child,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
