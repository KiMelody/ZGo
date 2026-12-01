import 'package:flutter/material.dart';

/// Shared bottom-sheet skeleton for form / menu sheets: keyboard inset,
/// safe area, a fraction-of-screen height cap and overflow scrolling in one
/// box, so landscape (≈390px tall) can no longer RenderFlex-overflow a
/// fixed `Column`.
///
/// The caller MUST open the sheet with `isScrollControlled: true` — without
/// it the modal caps the sheet at 9/16 screen height and this scaffold
/// never gets the room it is allowed to use. Content keeps its own
/// horizontal padding; this scaffold only owns the four behaviours above.
///
/// Already-compliant sheets with custom structures (AutomationSheet,
/// _FetchModelsSheet, _UsageSheet, _BackgroundWorksSheet, mention_sheet) stay
/// on their own skeletons by design.
///
/// [showZSheet] is the single entry point for sheets with a drag handle;
/// [zSheetScaffold] still only owns the content skeleton.
Widget zSheetScaffold(
  BuildContext context, {
  double maxHeightFactor = 0.85,
  required Widget child,
}) {
  return Padding(
    // Keyboard: lift the content above the IME (the sheet route sits above
    // the Scaffold, so the raw viewInsets apply here).
    padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
    child: SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * maxHeightFactor,
        ),
        child: SingleChildScrollView(child: child),
      ),
    ),
  );
}

/// Opens a modal bottom sheet whose drag handle also closes on tap. Looks and
/// lays out like a sheet opened with the framework's drag handle.
Future<T?> showZSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool isScrollControlled = false,
  bool useRootNavigator = false,
}) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: isScrollControlled,
    useRootNavigator: useRootNavigator,
    showDragHandle: false,
    builder: (sheetContext) => Stack(
      alignment: Alignment.topCenter,
      children: [
        const _ZSheetHandle(),
        Padding(
          padding: const EdgeInsets.only(top: kMinInteractiveDimension),
          child: builder(sheetContext),
        ),
      ],
    ),
  );
}

class _ZSheetHandle extends StatelessWidget {
  const _ZSheetHandle();

  @override
  Widget build(BuildContext context) {
    final route = ModalRoute.of(context);
    void close() {
      if (route != null && route.isCurrent) Navigator.of(context).pop();
    }

    return Semantics(
      label: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      container: true,
      button: true,
      onTap: close,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: close,
        child: SizedBox(
          width: kMinInteractiveDimension,
          height: kMinInteractiveDimension,
          child: Center(
            child: Container(
              // The framework's M3 defaults. The theme's dragHandleSize and
              // dragHandleColor are not read here; change these two lines to
              // restyle the handle.
              width: 32,
              height: 4,
              decoration: ShapeDecoration(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                shape: const StadiumBorder(),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
