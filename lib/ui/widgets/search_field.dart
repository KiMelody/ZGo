import 'package:flutter/material.dart';

import '../theme.dart';

/// Shared search input: 36dp tall, [ZRadius.field] corners, a leading search
/// glyph and a trailing clear button that only appears while the controller
/// has text. Filtering is deliberately left to the caller so each list can
/// decide whether it filters locally or debounces a remote query.
class SearchField extends StatelessWidget {
  final TextEditingController controller;
  final String hintText;

  /// Screen-reader label of the clear button (the official shared component
  /// calls it `clearLabel`).
  final String clearLabel;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onClear;

  const SearchField({
    super.key,
    required this.controller,
    required this.hintText,
    required this.clearLabel,
    this.onChanged,
    this.onClear,
  });

  void _clear() {
    controller.clear();
    final clear = onClear;
    if (clear != null) {
      clear();
    } else {
      onChanged?.call('');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        final hasText = value.text.isNotEmpty;
        return SizedBox(
          height: 36,
          child: TextField(
            controller: controller,
            onChanged: onChanged,
            textAlignVertical: TextAlignVertical.center,
            style: ZType.body,
            decoration: InputDecoration(
              isDense: true,
              hintText: hintText,
              contentPadding: EdgeInsets.zero,
              prefixIcon: const SizedBox(
                width: 36,
                height: 36,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: EdgeInsets.only(left: 12),
                    child: Icon(ZSymbols.search, size: 16),
                  ),
                ),
              ),
              prefixIconConstraints: const BoxConstraints(
                minWidth: 36,
                minHeight: 36,
              ),
              suffixIcon: hasText
                  ? IconButton(
                      tooltip: clearLabel,
                      onPressed: _clear,
                      icon: const Icon(ZSymbols.close, size: 18),
                      iconSize: 18,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 36,
                        height: 36,
                      ),
                    )
                  : null,
              suffixIconConstraints: const BoxConstraints(
                minWidth: 36,
                minHeight: 36,
              ),
            ),
          ),
        );
      },
    );
  }
}
