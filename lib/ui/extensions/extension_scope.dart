import 'package:flutter/material.dart';

import '../theme.dart';
import '../ui_settings.dart';
import '../widgets/section_status.dart';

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

/// In-section async state shared by the extension pages: loading,
/// unsupported, failed with retry, then empty. Copy is identical everywhere.
Widget extensionSectionStatus(
  BuildContext context, {
  required bool loading,
  required bool failed,
  required bool unsupported,
  required VoidCallback onRetry,
}) {
  if (loading) return const ZSectionStatus.loading();
  if (unsupported) {
    return ZSectionStatus.empty(
      message: tr(context, 'extensions.unsupported'),
    );
  }
  if (failed) {
    return ZSectionStatus.failed(
      message: tr(context, 'extensions.failed'),
      onRetry: onRetry,
    );
  }
  return ZSectionStatus.empty(message: tr(context, 'extensions.empty'));
}

/// Full-page state shown before the page has a session or a workspace scope.
/// [disconnectedIcon] stays page-specific; the workspace case is shared.
Widget? extensionScopeUnavailable(
  BuildContext context, {
  required bool sessionReady,
  required bool hasScope,
  required IconData disconnectedIcon,
}) {
  if (!sessionReady) {
    return ZEmptyState(
      icon: disconnectedIcon,
      title: tr(context, 'extensions.notConnected'),
      hint: tr(context, 'extensions.notConnectedHint'),
    );
  }
  if (!hasScope) {
    return ZEmptyState(
      icon: ZSymbols.folder_off,
      title: tr(context, 'extensions.noWorkspaceContext'),
      hint: tr(context, 'extensions.noWorkspaceContextHint'),
    );
  }
  return null;
}

/// Small scope pill used by the overview rows and the extension pages.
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

/// Page description block shared by the extension pages: scope pill, the
/// right-aligned count, the page title and one explanatory note. It renders
/// plain text under [ZPageFrame.description] instead of a summary card.
class ExtensionScopeHeader extends StatelessWidget {
  final ExtensionScopeKind scope;

  /// Project name on project pages, or the global configuration sentence.
  final String? title;

  /// The former summary line, kept at the top-right of the block.
  final String? countText;

  /// Page explanation; may span several lines.
  final String? note;

  const ExtensionScopeHeader({
    super.key,
    required this.scope,
    this.title,
    this.countText,
    this.note,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            ExtensionScopePill(scope: scope),
            const SizedBox(width: 12),
            // The summary is the only shrinkable part: on a 360dp viewport
            // at a raised text scale it ellipsizes instead of overflowing
            // the row (the pill keeps its intrinsic width).
            Expanded(
              child: countText == null
                  ? const SizedBox.shrink()
                  : Text(
                      countText!,
                      textAlign: TextAlign.end,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ZType.caption.copyWith(color: ZInk.muted(context)),
                    ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (title != null) Text(title!, style: ZType.heading),
        if (note != null) ...[
          const SizedBox(height: 4),
          Text(
            note!,
            style: ZType.sub.copyWith(color: ZInk.faint(context)),
          ),
        ],
      ],
    );
  }
}
