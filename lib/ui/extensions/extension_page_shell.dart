import 'package:flutter/material.dart';

import '../theme.dart';
import '../ui_settings.dart';
import '../widgets/pressable.dart';

/// Scope badge of an extension section / row.
enum ExtensionScopeKind { global, project, projectUser }

String _scopeKey(ExtensionScopeKind scope) => switch (scope) {
      ExtensionScopeKind.global => 'extensions.scope.global',
      ExtensionScopeKind.project => 'extensions.scope.project',
      ExtensionScopeKind.projectUser => 'extensions.scope.projectUser',
    };

/// Display name of one project projection: label, then path, then the shared
/// "no projects" copy.
String extensionProjectTitle(
  BuildContext context,
  Map<String, dynamic> project,
) {
  final label = project['label'];
  if (label is String && label.isNotEmpty) return label;
  final path = project['workspacePath'];
  return path is String && path.isNotEmpty
      ? path
      : tr(context, 'extensions.projectUnavailable');
}

/// Wire scope of one project projection. Only `workspacePath` and a non-empty
/// `workspaceIdentity` are sent; the display label never reaches the wire.
/// Returns null when the projection has no usable path.
Map<String, dynamic>? extensionProjectScope(Map<String, dynamic> project) {
  final path = project['workspacePath'];
  if (path is! String || path.isEmpty) return null;
  final identity = project['workspaceIdentity'];
  return {
    'workspacePath': path,
    if (identity is String && identity.isNotEmpty)
      'workspaceIdentity': identity,
  };
}

/// Small scope pill used by the overview rows and the subpage summary card.
class ExtensionScopePill extends StatelessWidget {
  final ExtensionScopeKind scope;

  const ExtensionScopePill({super.key, required this.scope});

  @override
  Widget build(BuildContext context) {
    final accent = scope != ExtensionScopeKind.global;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: ZInk.tile(context),
        borderRadius: BorderRadius.circular(ZRadius.pill),
      ),
      child: Text(
        tr(context, _scopeKey(scope)),
        style: ZType.caption.copyWith(
          color: accent ? ZInk.accentText(context) : ZInk.muted(context),
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}

/// Scope summary card shared by the five subpages: scope pill, title, the
/// right-aligned count and one explanatory line.
class ExtensionScopeCard extends StatelessWidget {
  final ExtensionScopeKind scope;
  final String title;
  final String? countText;
  final String? description;
  final Widget? trailing;

  const ExtensionScopeCard({
    super.key,
    required this.scope,
    required this.title,
    this.countText,
    this.description,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(ZSpacing.card),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                ExtensionScopePill(scope: scope),
                const Spacer(),
                if (countText != null)
                  Text(
                    countText!,
                    style: ZType.caption.copyWith(color: ZInk.muted(context)),
                  ),
                if (trailing != null) ...[
                  const SizedBox(width: 8),
                  trailing!,
                ],
              ],
            ),
            const SizedBox(height: 8),
            Text(title, style: ZType.heading),
            if (description != null) ...[
              const SizedBox(height: 4),
              Text(
                description!,
                style: ZType.sub.copyWith(color: ZInk.faint(context)),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Section label + note outside a card, then the card's row list with the
/// theme divider between rows.
class ExtensionSection extends StatelessWidget {
  final String label;
  final String? note;
  final List<Widget> rows;

  const ExtensionSection({
    super.key,
    required this.label,
    this.note,
    required this.rows,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: ZType.sub.copyWith(
                    fontWeight: FontWeight.w600,
                    color: ZInk.soft(context),
                  ),
                ),
              ),
              if (note != null)
                Text(
                  note!,
                  style: ZType.caption.copyWith(color: ZInk.faint(context)),
                ),
            ],
          ),
        ),
        Card(
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < rows.length; i++) ...[
                if (i != 0) const Divider(height: 1),
                rows[i],
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// One overview row: leading icon slot, title/subtitle, optional trailing
/// pill/control and the chevron. The row keeps a 44dp touch floor even when
/// it has no destination.
class ExtensionRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool showChevron;

  const ExtensionRow({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.trailing,
    this.onTap,
    this.showChevron = true,
  });

  @override
  Widget build(BuildContext context) {
    return ZPressRow(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: ZListRow.twoLineHeight),
        child: Padding(
          padding: ZListRow.padding,
          child: Row(
            children: [
              Container(
                width: ZListRow.leadingSize,
                height: ZListRow.leadingSize,
                decoration: BoxDecoration(
                  color: ZInk.tile(context),
                  borderRadius: BorderRadius.circular(ZRadius.field),
                ),
                child: Icon(
                  icon,
                  size: ZListRow.leadingIcon,
                  color: ZInk.muted(context),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: ZType.bodyStrong,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      subtitle,
                      style: ZType.caption.copyWith(color: ZInk.muted(context)),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              if (trailing != null) ...[
                const SizedBox(width: 8),
                trailing!,
              ],
              if (showChevron) ...[
                const SizedBox(width: 4),
                Icon(
                  ZSymbols.chevron_right,
                  size: 18,
                  color: ZInk.faint(context),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Centered full-page empty / unavailable state shared by the subpages.
class ExtensionEmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? hint;

  const ExtensionEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.hint,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(ZSpacing.emptyState),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 44, color: ZInk.ghost(context)),
            const SizedBox(height: 16),
            Text(
              title,
              textAlign: TextAlign.center,
              style: ZType.heading.copyWith(color: ZInk.solid(context)),
            ),
            if (hint != null) ...[
              const SizedBox(height: 8),
              Text(
                hint!,
                textAlign: TextAlign.center,
                style: ZType.body.copyWith(color: ZInk.faint(context)),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Centered one-line state for a search query with no matches. The copy is
/// passed in by each list; the padding matches the full-page empty state so
/// the line does not hug the surrounding cards.
class ExtensionSearchEmpty extends StatelessWidget {
  final String label;

  const ExtensionSearchEmpty({super.key, required this.label});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: ZSpacing.card,
        vertical: ZSpacing.emptyState,
      ),
      child: Center(
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: ZType.sub.copyWith(color: ZInk.soft(context)),
        ),
      ),
    );
  }
}

/// Shared async body for the subpages: loading, failed + retry, empty,
/// unsupported (no retry) and data.
class ExtensionAsyncBody extends StatelessWidget {
  final bool loading;
  final bool failed;
  final bool unsupported;
  final bool empty;
  final VoidCallback? onRetry;
  final Widget? child;

  const ExtensionAsyncBody({
    super.key,
    this.loading = false,
    this.failed = false,
    this.unsupported = false,
    this.empty = false,
    this.onRetry,
    this.child,
  });

  @override
  Widget build(BuildContext context) {
    if (loading) {
      return const SizedBox(
        height: 72,
        child: Center(
          child: SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }
    if (unsupported) {
      return _message(context, tr(context, 'extensions.unsupported'));
    }
    if (failed) {
      return _message(
        context,
        tr(context, 'extensions.failed'),
        onRetry: onRetry,
      );
    }
    if (empty) {
      return _message(context, tr(context, 'extensions.empty'));
    }
    return child ?? const SizedBox.shrink();
  }

  Widget _message(BuildContext context, String text, {VoidCallback? onRetry}) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(ZSpacing.card, 12, ZSpacing.card, 16),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              style: ZType.sub.copyWith(color: ZInk.faint(context)),
            ),
          ),
          if (onRetry != null)
            TextButton(
              onPressed: onRetry,
              child: Text(tr(context, 'tasks.retry')),
            ),
        ],
      ),
    );
  }
}
