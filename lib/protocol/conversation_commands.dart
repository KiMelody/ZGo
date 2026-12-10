// The named conversation-command surface of a ConversationTransport
// (native addition, task 10-29-conversation-commands-grouping). The wire
// body stays bundle-ported in conversation_transport.dart (ADR-0013); this
// interface only narrows what UI code can reach — the infrastructure
// surface (sendCommand raw envelope, session/channels, subscription
// bookkeeping) is intentionally NOT on it.
import 'package:flutter/foundation.dart';

import 'command_ledger.dart';
import 'conversation_transport.dart';

/// Conversation V4 commands of the active workspace, as consumed by the
/// chat UI: sends, lifecycle, model/config switches, queue/interaction
/// operations, files/plans, attachments and row edits.
///
/// Implemented by [ConversationTransport]; every signature (including
/// parameter defaults) mirrors the implementation verbatim, and the wire
/// payloads are unchanged. Callers holding this type cannot reach the bare
/// [ConversationTransport.sendCommand] envelope or the underlying bridge
/// session — only [degraded] of the session state is exposed, because the
/// loading placeholder listens to it.
abstract interface class ConversationCommands {
  // ------------------------------------------------- sending & control

  /// Sends a plain message (`sendText`) with optional attachments,
  /// structured selection quotes and automation/off-peak routing fields.
  Future<dynamic> sendText(
    String sessionId,
    String text, {
    List<Map<String, dynamic>>? attachments,
    List<Map<String, dynamic>>? conversationQuotes,
    String? heldQueueDisposition,
    List<String>? expectedHeldQueueItemIds,
    String? automationId,
    String? offPeakTaskId,
    String? offPeakRunType,
    String? botDeliveryTarget,
    List<String>? toolDisallowlist,
  });

  /// `sendText` with explicit delivery semantics:
  /// 'startNow' | 'queue' | 'guide' (web composer behavior).
  Future<dynamic> sendTextWithDelivery(
    String sessionId,
    String text, {
    required String requestedDelivery,
    String? heldQueueDisposition,
    List<String>? expectedHeldQueueItemIds,
  });

  /// Sends one `sendText` and classifies the outcome (sent / rejected /
  /// queued / failed) — the chat composer's plain-send path. Only THIS
  /// call parks the message in the offline replayable queue (ADR-0010).
  Future<SendTextResult> sendTextOrQueue(
    String sessionId,
    String text, {
    List<Map<String, dynamic>>? attachments,
    List<Map<String, dynamic>>? conversationQuotes,
    String? heldQueueDisposition,
  });

  Future<dynamic> sendGoalCommand(
    String sessionId,
    String text, {
    String? displayText,
    String? heldQueueDisposition,
    List<String>? expectedHeldQueueItemIds,
  });

  Future<dynamic> pauseGoal(String sessionId);

  Future<dynamic> resumeGoal(String sessionId);

  /// Stops the running turn. When the snapshot names the running
  /// foreground execution, [expectedForegroundExecutionId] rides the
  /// payload so the desktop can refuse a stale target
  /// (`guard.stopTargetChanged`, design 11-24 §2); omitted → empty payload.
  Future<dynamic> stop(
    String sessionId, {
    String? expectedForegroundExecutionId,
  });

  Future<dynamic> compact(String sessionId);

  Future<dynamic> retryTurn(String sessionId, Map<String, dynamic> target);

  // ------------------------------------------------------ session lifecycle

  /// Creates a session in [workspaceId]; returns the new sessionId.
  Future<String> createSession(
    String workspaceId, {
    String? firstText,
    List<Map<String, dynamic>>? attachments,
    Map<String, dynamic>? config,
    String? runtimeModel,
    List<String>? mcpServers,
    Duration timeout = const Duration(seconds: 90),
  });

  /// Creates a selection-side (auxiliary) chat attached to
  /// [parentSessionId] ("ask in side chat"); returns the new sessionId.
  Future<String> createSelectionSideSession(
    String parentSessionId, {
    String? firstText,
    Map<String, dynamic>? modelSelection,
    Duration timeout = const Duration(seconds: 60),
  });

  Future<dynamic> deleteSession(String sessionId);

  Future<dynamic> renameSession(String sessionId, String title);

  Future<dynamic> forkAssistant(
    String sessionId,
    Map<String, dynamic> target,
  );

  // ------------------------------------------------------ model & config

  /// Switches model config. provider/model/thought are all required by the
  /// protocol schema — pass current values for the ones not changing.
  Future<dynamic> switchModelConfig(
    String sessionId, {
    required String provider,
    required String model,
    required String thought,
  });

  /// build / edit / plan / yolo.
  Future<dynamic> switchCollaborationMode(String sessionId, String mode);

  /// queue / guide followup.
  Future<dynamic> setFollowupMode(String sessionId, String mode);

  // -------------------------------------------------- queue & interactions

  Future<dynamic> sendQueuedNow(String sessionId, String queueItemId);

  Future<dynamic> editQueueItem(
    String sessionId,
    String queueItemId,
    String newText,
  );

  Future<dynamic> deleteQueueItem(String sessionId, String queueItemId);

  Future<dynamic> setAutoDrain(String sessionId, bool autoDrain);

  /// Moves [queueItemId] directly before [beforeQueueItemId] in the held
  /// queue (`null` = move to the end). CAS command per the web schema.
  Future<dynamic> reorderQueueItem(
    String sessionId,
    String queueItemId,
    String? beforeQueueItemId,
  );

  /// Defers the interaction auto-resolution timer (desktop setting
  /// 「提问自动继续」≈ 5 minutes). No CAS fields in the web schema.
  Future<dynamic> snoozeInteractionAutoResolution(
    String sessionId,
    String interactionId,
  );

  Future<dynamic> resolveInteraction(
    String sessionId,
    String interactionId, {
    String? optionId,
    String? freeText,
    String? action,
    Map<String, dynamic>? content,
  });

  // --------------------------------------------------------- files & plans

  Future<dynamic> applyFileRewind(
    String sessionId,
    Map<String, dynamic> target,
  );

  Future<dynamic> plans(String sessionId);

  /// Workflow run summaries (`conversationWorkflowRunsV4`, desktop 4.0.0):
  /// one `{...scope, sessionId, limit?}` argument, `limit` clamped to
  /// 1..64 (wire schema). Answers the run header list (`runs` of the
  /// answer); an unsupported / missing method degrades to an empty list —
  /// the mirror stays the display source.
  Future<List<Map<String, dynamic>>> conversationWorkflowRunsV4(
    String sessionId, {
    int? limit,
  });

  /// One run's artifact list (`conversationWorkflowRunArtifactsV4`, desktop
  /// 4.0.0): `{...scope, sessionId, runId}`. Answers the `artifacts` list;
  /// unsupported / missing degrades to empty.
  Future<List<Map<String, dynamic>>> conversationWorkflowRunArtifactsV4(
    String sessionId, {
    required String runId,
  });

  Future<dynamic> fileChanges(
    String sessionId, {
    required Map<String, dynamic> target,
    int? baseRevision,
    String? baseLogEpoch,
  });

  Future<dynamic> fileRewindPreview(
    String sessionId, {
    required Map<String, dynamic> target,
    int? baseRevision,
    String? baseLogEpoch,
  });

  /// Cancels a background work item (terminal / subagent banner ✕).
  Future<dynamic> cancelBackgroundWork(String sessionId, String workId);

  /// Stops one running subagent (`stopSubagent`, official 4.2.0): the wire
  /// schema is strict `{taskId, executionId}`, both taken from the running
  /// entry's `stopControl`. Answers the raw command ack map so callers can
  /// classify success / capability / rejection themselves.
  Future<Map<String, dynamic>> stopSubagent(
    String sessionId, {
    required String taskId,
    required String executionId,
  });

  /// Resumes a stopped workflow run (`resumeWorkflowRun`, official 4.0.0
  /// command; `workId` is the run's `runId`, design 11-24 §2.1). Answers the
  /// raw command ack map so callers classify success / rejection by
  /// `status` / `reasonCode` and read `result.{runId, toolCallId,
  /// supersededRunId?}`; a `fault.command.capabilityUnsupported` ack latches
  /// the feature off at the state layer.
  Future<Map<String, dynamic>> resumeWorkflowRun(
    String sessionId, {
    required String workId,
    String? name,
  });

  /// Re-tunes a live workflow run (`amendWorkflowRunSettings`, official
  /// 4.0.0; `workId` is the run's `runId`). Payload carries only the
  /// supplied fields (`maxConcurrency` >= 1 per the wire schema). An
  /// omitted `subagentModel` keeps the run's current model; an explicit
  /// `null` means the session model, expressed by `useSessionModel: true`
  /// (mutually exclusive with `subagentModel`). Answers the raw ack map
  /// like [resumeWorkflowRun].
  Future<Map<String, dynamic>> amendWorkflowRunSettings(
    String sessionId, {
    required String workId,
    String? subagentModel,
    int? maxConcurrency,
    bool useSessionModel = false,
  });

  /// Reads one poll of a background bash work item's live output
  /// (`backgroundBashOutputV4`, desktop 4.0.0). The transport probes the
  /// method at runtime; a desktop without the method (or refusing it)
  /// answers an [BackgroundBashOutput.isUnsupported] result instead of
  /// throwing.
  Future<BackgroundBashOutput> backgroundBashOutput(
    String sessionId, {
    required String workId,
  });

  /// Answers the `workspaceHookReview` interaction (3.12.3 workspace
  /// hooks); [reviewItemIds] carries the checked hooks.
  Future<dynamic> respondWorkspaceHookReview(
    String sessionId,
    Map<String, dynamic> frame,
    List<String> reviewItemIds,
  );

  /// Asks the desktop to open the pending workspace-hook review (R4,
  /// design 11-24 §4). The desktop schema is strict
  /// `{sessionId, workspaceIdentity, bundleDigest}`; the review content
  /// arrives later as a new `workspaceHookReview` pending interaction, not
  /// in the ack.
  Future<dynamic> requestWorkspaceHookReview(
    String sessionId, {
    required String workspaceIdentity,
    required String bundleDigest,
  });

  /// Backwards history page (`conversationRowsRangeV4`); the cursor
  /// contract lives in the protocol guidelines (rowsRange 翻页游标契约).
  Future<dynamic> rowsRange(
    String sessionId, {
    int? beforeRowId,
    int limit = 60,
  });

  // ---------------------------------------------------- attachments & rows

  /// Uploads an attachment (begin/chunk/commit). Returns the attachment
  /// descriptor `{ref, fileName, mime, bytes}` to be passed to sendText /
  /// createSession. [onBegin] reports the upload id right after the begin
  /// call succeeds, so the caller can abort a removed upload (design 3.2).
  Future<Map<String, dynamic>> attachmentPut(
    String sessionId, {
    required String fileName,
    required String mime,
    required Uint8List bytes,
    void Function(double progress)? onProgress,
    void Function(String uploadId)? onBegin,
  });

  /// Aborts one staged attachment upload (`v4/attachment/abort`, design
  /// 3.2). Failures — including the method not existing on old desktops —
  /// are logged only, never thrown.
  Future<void> attachmentAbort(String sessionId, String uploadId);

  /// Aborts every begun, not yet committed upload of [sessionId]
  /// (leaving the chat page, design 3.2).
  Future<void> attachmentAbortInFlight(String sessionId);

  /// Reads an attachment (for previews). Returns `{bytes, mediaType}`.
  Future<({Uint8List bytes, String? mediaType})> attachmentRead(
    String sessionId, {
    required String ref,
  });

  /// Edits a sent user query. `workspaceMode` is the 3.14+ edit-rewind
  /// switch ('preserve' is the wire default — only 'rewind' goes on the
  /// wire).
  Future<dynamic> editUserQuery(
    String sessionId,
    Map<String, dynamic> target,
    String newText, {
    String? workspaceMode,
  });

  /// like / dislike / null on an assistant row. Target is
  /// `{rowId, entityId}` (entityId optional for some row kinds).
  Future<dynamic> setAssistantFeedback(
    String sessionId,
    Map<String, dynamic> target,
    String? feedback,
  );

  // ------------------------------------------------------------- degraded

  /// Bridge degradation flag of the underlying bridge session: non-null
  /// while the native bridge is down/rebuilding. Same state source as the
  /// send path's queue decision; the loading placeholder listens to it.
  ValueListenable<String?> get degraded;

  /// Terminal settlements of suspended commands (task 11-13): delivered /
  /// rejected / failed / timedOut, with [CommandLedgerOutcome.rootCommandId]
  /// binding a chain's resend back to the chip that waits on it. Internal
  /// transitions and `switchModelConfig` are never emitted.
  Stream<CommandLedgerOutcome> get commandOutcomes;
}

/// One `backgroundBashOutputV4` answer (desktop 4.0.0, task
/// 11-24-alignment-core-gaps R3): `{kind: 'output', status, output}` while
/// the work item is observable, `{kind: 'unsupported', workId}` when the
/// desktop runtime cannot serve the read. `kind` values other than those
/// two (or an unparseable answer) mean the item is gone / unavailable;
/// callers stop polling and show their error state.
class BackgroundBashOutput {
  final String kind;
  final String status;
  final String output;

  const BackgroundBashOutput({
    required this.kind,
    this.status = '',
    this.output = '',
  });

  bool get isOutput => kind == 'output';

  bool get isUnsupported => kind == 'unsupported';

  bool get isRunning => isOutput && status == 'running';
}

/// Whether a `stop` ack is the desktop's "the expected foreground execution
/// is not the one running any more" rejection (`guard.stopTargetChanged`,
/// design 11-24 §2). Ack shape (desktop asar, research
/// official-stop-command Q2 errata):
/// `{commandId, status, reasonCode?, message?, revisionAtDecision, result?}`.
bool isStopTargetChangedAck(Object? ack) =>
    ack is Map &&
    ack['status'] == 'rejected' &&
    ack['reasonCode'] == 'guard.stopTargetChanged';

/// The wire's capability refusal for a V4 envelope command the desktop does
/// not serve (research workflow-controls-evidence §R1: the runtime throws
/// `V4CapabilityUnsupportedError`, which surfaces in the ack map as a
/// `rejected` + this `reasonCode` — never as an exception).
const String commandCapabilityUnsupportedReasonCode =
    'fault.command.capabilityUnsupported';

/// Whether [ack] is that capability refusal. Only this exact pair may
/// disable a workflow-control capability bit at the state layer — business
/// rejections (`not_running` / `not_found` / …) keep the feature enabled.
bool isCapabilityUnsupportedAck(Map<String, dynamic> ack) =>
    ack['status'] == 'rejected' &&
    ack['reasonCode'] == commandCapabilityUnsupportedReasonCode;
