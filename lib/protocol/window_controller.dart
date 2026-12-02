import 'channel_client.dart';
import 'method_probe.dart';

/// Thrown when the desktop does not serve the archived-deletion pair
/// (`window-controller.previewArchivedTaskDeletion` /
/// `.permanentlyDeleteArchivedTask`). The methods only exist on desktop
/// ≥3.18.0 (3.17.1 answers `Method not found: <name>`); the state layer
/// caches that verdict and this type is the degrade signal the UI falls
/// back on.
class ArchivalPreviewUnavailable implements Exception {
  /// Raw desktop message when the port translated an unknown-method reply.
  final String? message;

  const ArchivalPreviewUnavailable([this.message]);

  @override
  String toString() =>
      'ArchivalPreviewUnavailable${message == null ? '' : ': $message'}';
}

/// Thrown when the desktop does not serve the BATCH preview
/// (`window-controller.previewArchivedTaskDeletions`). Unlike
/// [ArchivalPreviewUnavailable] this never means the session cannot delete
/// permanently: the state layer degrades to per-task previews for the rest
/// of the connection instead of flipping [ArchivalPreviewUnavailable]'s
/// verdict.
class ArchivalBatchPreviewUnavailable implements Exception {
  /// Raw desktop message when the port translated an unknown-method reply.
  final String? message;

  const ArchivalBatchPreviewUnavailable([this.message]);

  @override
  String toString() =>
      'ArchivalBatchPreviewUnavailable${message == null ? '' : ': $message'}';
}

/// Tightened unknown-method verdict for the archived-deletion pair.
///
/// Deliberately NOT `MethodProbe.missingMethod`: that vocabulary includes a
/// bare `not found`, and a false positive here would disable the permanent
/// delete for the whole session. The desktop's wording for a missing
/// controller method is `Method not found: <name>`; the anchored regex pins
/// the verdict to our two methods. The right boundary is load-bearing:
/// `previewArchivedTaskDeletions` (the batch method) contains
/// `previewArchivedTaskDeletion`, and a plural miss must NOT be read as
/// "this desktop cannot delete permanently". Matching is unanchored on the
/// left because relay / wrapper layers may prefix the text.
final RegExp _archivalDeletionMethodMissingPattern = RegExp(
  r'Method not found: (previewArchivedTaskDeletion(?![A-Za-z0-9_])'
  r'|permanentlyDeleteArchivedTask(?![A-Za-z0-9_]))',
);

bool isArchivalDeletionMethodMissing(Object error) =>
    error is ChannelRpcError &&
    _archivalDeletionMethodMissingPattern.hasMatch(error.message);

/// Unknown-method verdict for the batch preview ONLY. Same tightened shape
/// (wording prefix + right boundary) as [isArchivalDeletionMethodMissing];
/// the plural method name must not match the singular verdict above.
final RegExp _archivalBatchPreviewMethodMissingPattern = RegExp(
  r'Method not found: previewArchivedTaskDeletions(?![A-Za-z0-9_])',
);

bool isArchivalBatchPreviewMethodMissing(Object error) =>
    error is ChannelRpcError &&
    _archivalBatchPreviewMethodMissingPattern.hasMatch(error.message);

/// The controller's "source unavailable" refusal
/// (`session-data.unavailable`, desktop 3.18.0). NOT a downgrade trigger:
/// the old `deleteArchived*` path would only hide the row from lists instead
/// of deleting it for real, so callers surface the official
/// `archives.reason.unavailable` copy instead of falling back.
bool isArchiveDeletionUnavailableError(Object error) =>
    error is ChannelRpcError &&
    error.message.contains('session-data.unavailable');

/// `window-controller` archived-deletion facade (desktop 3.18.0).
///
/// Wire evidence: research/asar-3.18.0.md. Both calls address one task as
/// `{address: {workspacePath, workspaceIdentity?, taskId}}` — the address is
/// `.strict()` desktop-side, so the port sends exactly those keys and
/// nothing else. Preview returns the revision an execute must echo back;
/// execute returns ONE per-task status object (not the batch buckets of
/// `purgeSessionData`).
class WindowControllerPort {
  /// Binds the channel RPC: the port owns the fixed `window-controller`
  /// channel name, method/args vary per call (`Channels.windowController`).
  final Future<dynamic> Function(
    String channel,
    String method,
    List<Object?> args,
  )
  call;

  /// Workspace scope (workspacePath/identity) of the target taskId —
  /// same seam as [TaskCommandsPort]'s `scopeOf`, wired to
  /// `TaskHomeService.taskScopeFor`.
  final Map<String, dynamic> Function(String taskId) scopeOf;

  WindowControllerPort(
    this.call, {
    Map<String, dynamic> Function(String taskId)? scope,
  }) : scopeOf = scope ?? ((_) => const {});

  late final MethodProbe _probe = MethodProbe(
    (method, args) => call(Channels.windowController, method, args),
  );

  // Official 3.18.0 names, single candidates (source-confirmed; see
  // research/asar-3.18.0.md). Unknown-method replies become
  // [ArchivalPreviewUnavailable] instead of being probed further — there is
  // no older alias to try.
  static const _previewMethods = ['previewArchivedTaskDeletion'];
  static const _executeMethods = ['permanentlyDeleteArchivedTask'];

  /// Official 4.0.0 batch preview, single candidate (no older alias).
  static const _batchPreviewMethods = ['previewArchivedTaskDeletions'];

  /// Strict `address` object: exactly workspacePath/workspaceIdentity/taskId
  /// (the desktop schema rejects extra keys — sourceServerId/remoteSessionId
  /// addresses are not modelled by ZGo).
  Map<String, dynamic> _address(String taskId, Map<String, dynamic>? scope) {
    final s = scope ?? scopeOf(taskId);
    return {
      'workspacePath': s['workspacePath'],
      if (s['workspaceIdentity'] != null)
        'workspaceIdentity': s['workspaceIdentity'],
      'taskId': taskId,
    };
  }

  /// Checks deletion scope and returns the revision an execute must carry.
  /// Throws [ArchivalPreviewUnavailable] on an unknown-method reply; every
  /// other failure (validation, timeout, `session-data.unavailable`)
  /// rethrows untouched.
  Future<ArchivalDeletionPreview> previewArchivedDeletion(
    String taskId, {
    Map<String, dynamic>? scope,
  }) async {
    try {
      final res = await _probe.run(
        'previewArchivedDeletion',
        _previewMethods,
        argsOf: (_) => <Object?>[
          {'address': _address(taskId, scope)},
        ],
      );
      if (res is! Map) {
        throw StateError('windowController.previewArchivedDeletion: '
            'unexpected answer ${res.runtimeType}');
      }
      return ArchivalDeletionPreview.fromMap(res);
    } on ChannelRpcError catch (e) {
      if (isArchivalDeletionMethodMissing(e)) {
        throw ArchivalPreviewUnavailable(e.message);
      }
      rethrow;
    }
  }

  /// Permanently deletes one archived task (with its fork cascade) using the
  /// revision from [previewArchivedDeletion]. `operationId` makes the call
  /// idempotent desktop-side; ZGo does not auto-retry, so it is generated
  /// per attempt. Throws [ArchivalPreviewUnavailable] on an unknown-method
  /// reply, every other failure rethrows untouched.
  Future<ArchivalDeletionResult> permanentlyDeleteArchived(
    String taskId, {
    required String revision,
    required String operationId,
    Map<String, dynamic>? scope,
  }) async {
    try {
      final res = await _probe.run(
        'permanentlyDeleteArchived',
        _executeMethods,
        argsOf: (_) => <Object?>[
          {
            'address': _address(taskId, scope),
            'revision': revision,
            'operationId': operationId,
          },
        ],
      );
      if (res is! Map) {
        throw StateError('windowController.permanentlyDeleteArchived: '
            'unexpected answer ${res.runtimeType}');
      }
      return ArchivalDeletionResult.fromMap(res);
    } on ChannelRpcError catch (e) {
      if (isArchivalDeletionMethodMissing(e)) {
        throw ArchivalPreviewUnavailable(e.message);
      }
      rethrow;
    }
  }

  /// Official 4.0.0 batch precheck: ONE wire call for a batch of archived
  /// tasks, `{addresses: [address, ...]}`, answered with
  /// `{results: [{preview}|{error:{code}}, ...]}` positionally matching the
  /// input. The port does not slice batches (the caller owns the 20-slice;
  /// the protocol cap is 100).
  ///
  /// An unknown-method reply for the batch method throws
  /// [ArchivalBatchPreviewUnavailable] — the state layer falls back to
  /// per-task previews for the rest of the connection. Every other failure
  /// (including a length mismatch) surfaces as its own error: the caller
  /// records the whole batch as failed instead of degrading.
  Future<List<ArchivalPrecheckResult>> previewArchivedDeletions(
    List<String> taskIds,
  ) async {
    final Map<dynamic, dynamic> res;
    try {
      final raw = await _probe.run(
        'previewArchivedDeletions',
        _batchPreviewMethods,
        argsOf: (_) => <Object?>[
          {
            'addresses': [
              for (final taskId in taskIds) _address(taskId, null),
            ],
          },
        ],
      );
      if (raw is! Map) {
        throw StateError('windowController.previewArchivedDeletions: '
            'unexpected answer ${raw.runtimeType}');
      }
      res = raw;
    } on ChannelRpcError catch (e) {
      if (isArchivalBatchPreviewMethodMissing(e)) {
        throw ArchivalBatchPreviewUnavailable(e.message);
      }
      rethrow;
    }
    final results = res['results'];
    if (results is! List || results.length != taskIds.length) {
      throw StateError('windowController.previewArchivedDeletions: '
          'expected ${taskIds.length} results, got '
          '${results is List ? results.length : results.runtimeType}');
    }
    return [
      for (final item in results)
        if (item is Map && item['preview'] is Map)
          ArchivalPrecheckResult.preview(
            ArchivalDeletionPreview.fromMap(item['preview'] as Map),
          )
        else if (item is Map && item['error'] is Map)
          ArchivalPrecheckResult.error(
            _errorCodeOf((item['error'] as Map)['code']),
          )
        else
          // Official wording for an entry that is neither shape; the UI maps
          // it to the generic "cannot inspect or delete" reason.
          const ArchivalPrecheckResult.error('missing-result'),
    ];
  }
}

/// Desktop `error.code` passthrough: a non-empty string, else the official
/// fallback `session-data.unavailable` (see `XD` in the 4.0.0 bundle).
String _errorCodeOf(dynamic raw) =>
    raw is String && raw.isNotEmpty ? raw : 'session-data.unavailable';

/// One archived-deletion preview of a batch answer: EITHER a [preview] OR an
/// [errorCode] (desktop `{preview}` / `{error:{code}}` union, strictly one
/// side). The batch state layer maps a failed entry to the UI's
/// "cannot delete now" section using [errorCode].
class ArchivalPrecheckResult {
  /// Parsed preview when the desktop answered `{preview}`; null for errors.
  final ArchivalDeletionPreview? preview;

  /// Desktop `error.code` when the desktop answered `{error}`; null when a
  /// preview was returned.
  final String? errorCode;

  const ArchivalPrecheckResult.preview(this.preview)
      : assert(preview != null),
        errorCode = null;

  const ArchivalPrecheckResult.error(this.errorCode)
      : assert(errorCode != null),
        preview = null;

  @override
  String toString() => preview != null
      ? 'ArchivalPrecheckResult(preview: ${preview!.revision})'
      : 'ArchivalPrecheckResult(error: $errorCode)';
}

/// A session reference inside a preview answer (`forks[]` and the
/// `referrers[]` of `retainedArtifacts[]` share the `{sessionId, title}`
/// shape). [title] can be empty; the UI falls back to [sessionId].
class ArchivalSessionRef {
  final String sessionId;
  final String title;

  const ArchivalSessionRef({required this.sessionId, required this.title});

  factory ArchivalSessionRef.fromMap(Map<dynamic, dynamic> raw) =>
      ArchivalSessionRef(
        sessionId: '${raw['sessionId'] ?? ''}',
        title: '${raw['title'] ?? ''}',
      );
}

/// One entry of `retainedArtifacts[]` in a preview answer: a private
/// attachment kept because another session still references it.
class ArchivalRetainedArtifact {
  final String sessionId;
  final String artifactId;
  final String fileName;

  /// Sessions that still reference the file (UI joins their titles).
  final List<ArchivalSessionRef> referrers;

  const ArchivalRetainedArtifact({
    required this.sessionId,
    required this.artifactId,
    required this.fileName,
    this.referrers = const [],
  });

  factory ArchivalRetainedArtifact.fromMap(Map<dynamic, dynamic> raw) =>
      ArchivalRetainedArtifact(
        sessionId: '${raw['sessionId'] ?? ''}',
        artifactId: '${raw['artifactId'] ?? ''}',
        fileName: '${raw['fileName'] ?? ''}',
        referrers: _sessionRefs(raw['referrers']),
      );
}

/// Preview answer of `previewArchivedTaskDeletion`:
/// `{sessionId, revision, sessionIds[], forks[], retainedArtifacts[],
/// deletedFiles, blockedReason?, incomplete, completed}`.
///
/// Tolerant parse: unknown fields are ignored; `forks[]` /
/// `retainedArtifacts[]` default to `const []` when absent or malformed,
/// `deletedFiles` defaults to 0 when absent. `completed` is not modelled —
/// the state layer only needs the blocked/incomplete verdicts the desktop
/// already folded into `blockedReason`.
class ArchivalDeletionPreview {
  /// Opaque revision the matching execute must echo back.
  final String revision;

  /// Sessions this delete covers, including the fork cascade. The first is
  /// the task itself; `length - 1` is the official "owned child sessions"
  /// count.
  final List<String> sessionIds;

  /// `running | in-use | not-found | not-archived | unavailable | changed`
  /// when the delete is blocked; null otherwise.
  final String? blockedReason;

  /// Official semantics: the previous permanent delete was not confirmed
  /// complete — retryable, not a data-integrity veto.
  final bool incomplete;

  /// Official `archives.deleteItem` third placeholder (private attachment /
  /// execution-record files).
  final int deletedFiles;

  /// Independent forks kept after the delete (official `archives.keepFork`
  /// lines). Empty when the desktop answer lacks the field.
  final List<ArchivalSessionRef> forks;

  /// Private attachments kept because another session still references them
  /// (official `archives.keepAttachment` lines). Empty when absent.
  final List<ArchivalRetainedArtifact> retainedArtifacts;

  const ArchivalDeletionPreview({
    required this.revision,
    required this.sessionIds,
    required this.blockedReason,
    required this.incomplete,
    required this.deletedFiles,
    this.forks = const [],
    this.retainedArtifacts = const [],
  });

  factory ArchivalDeletionPreview.fromMap(Map<dynamic, dynamic> raw) =>
      ArchivalDeletionPreview(
        revision: '${raw['revision'] ?? ''}',
        sessionIds: _stringList(raw['sessionIds']),
        blockedReason: raw['blockedReason'] is String &&
                (raw['blockedReason'] as String).isNotEmpty
            ? raw['blockedReason'] as String
            : null,
        incomplete: raw['incomplete'] == true,
        deletedFiles:
            raw['deletedFiles'] is num ? (raw['deletedFiles'] as num).toInt() : 0,
        forks: _sessionRefs(raw['forks']),
        retainedArtifacts: _retainedArtifacts(raw['retainedArtifacts']),
      );
}

/// Execute answer of `permanentlyDeleteArchivedTask` — ONE task object:
/// `{sessionId, status: deleted|blocked|incomplete, sessionIds[],
/// retainedArtifacts, reason?}` (the `{deleted[], kept[], failed[]}` buckets
/// belong to `purgeSessionData`, not this surface).
class ArchivalDeletionResult {
  /// `deleted | blocked | incomplete`.
  final String status;

  /// Sessions actually removed when [status] is `deleted` (fork cascade
  /// included) — the tombstone list; empty for blocked/incomplete answers
  /// the desktop did not detail.
  final List<String> sessionIds;

  /// Free-form desktop reason for blocked/incomplete (NOT the six-value
  /// preview enum).
  final String? reason;

  /// Number of referenced attachments kept after a `deleted` answer (official
  /// `archives.deletedResult` count; the preview-side `retainedArtifacts` is
  /// a LIST — here it is a plain count). Defaults to 0 when absent.
  final int retainedArtifacts;

  const ArchivalDeletionResult({
    required this.status,
    required this.sessionIds,
    required this.reason,
    this.retainedArtifacts = 0,
  });

  factory ArchivalDeletionResult.fromMap(Map<dynamic, dynamic> raw) =>
      ArchivalDeletionResult(
        status: '${raw['status'] ?? ''}',
        sessionIds: _stringList(raw['sessionIds']),
        reason: raw['reason'] is String && (raw['reason'] as String).isNotEmpty
            ? raw['reason'] as String
            : null,
        retainedArtifacts: raw['retainedArtifacts'] is num
            ? (raw['retainedArtifacts'] as num).toInt()
            : 0,
      );
}

List<String> _stringList(dynamic value) => [
  if (value is List)
    for (final item in value)
      if (item is String && item.isNotEmpty) item,
];

/// Tolerant `{sessionId, title}` list parse: anything that is not a map is
/// skipped, missing keys become empty strings.
List<ArchivalSessionRef> _sessionRefs(dynamic value) => [
  if (value is List)
    for (final item in value)
      if (item is Map) ArchivalSessionRef.fromMap(item),
];

/// Tolerant `retainedArtifacts[]` parse; malformed entries are skipped.
List<ArchivalRetainedArtifact> _retainedArtifacts(dynamic value) => [
  if (value is List)
    for (final item in value)
      if (item is Map) ArchivalRetainedArtifact.fromMap(item),
];