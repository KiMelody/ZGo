import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/conversation.dart';
import 'package:zgo/protocol/file_service.dart';
import 'package:zgo/protocol/git_service.dart';
import 'package:zgo/state/chat_draft_store.dart';
import 'package:zgo/state/device_session.dart';
import 'package:zgo/state/entitlement_poller.dart';
import 'package:zgo/state/quota_reset.dart';
import 'package:zgo/state/side_chat_registry.dart';

/// `Symbol("name")` → `name`. noSuchMethod hands out symbols and Flutter
/// has no reflection; the toString shape is the stable SDK contract.
String _symbolName(Symbol s) =>
    RegExp(r'^Symbol\("(.*)"\)$').firstMatch(s.toString())?.group(1) ?? '$s';

/// Shared call recorder: one list per fixture, injected into every role
/// fake — assertions see one ordered stream regardless of which role
/// carried the call (the historical single-gateway shape, preserved).
class RecordingCalls {
  /// Every recorded call as (method, positionalArgs).
  final List<(String, List<Object?>)> calls = [];

  /// Strict mode — see [ChatGatewayBundle]. Do not flip in assertion tests.
  bool strict = false;

  /// Records (method, args) and returns the default `accepted` ack.
  dynamic accept(String method, [List<Object?> args = const []]) {
    calls.add((method, args));
    return const {'status': 'accepted'};
  }
}

/// Records Conversation V4 commands and answers `accepted` — the loose
/// default so tests pay no command-group tax. Shared by
/// [FakeConversation] and the bundle.
///
/// Commands whose recorded shape tests assert on (createSession /
/// sendTextOrQueue / resolveInteraction / forkAssistant /
/// createSelectionSideSession / rowsRange / attachments) are overridden
/// explicitly to keep the historical recording shape; everything else
/// falls through to noSuchMethod (out of scope for this narrowing — the
/// command group itself is a protocol surface, task
/// 10-29-conversation-commands-grouping).
class RecordingConversationTransport implements ConversationTransport {
  RecordingConversationTransport(this._accept, this._strictIsOn);

  /// Records (method, args) and returns the default `accepted` ack.
  final dynamic Function(String method, List<Object?> args) _accept;
  final bool Function() _strictIsOn;

  /// Terminal ledger settlements for the suspension-chip tests: the real
  /// transport forwards the ledger's broadcast stream.
  final StreamController<CommandLedgerOutcome> _outcomes =
      StreamController<CommandLedgerOutcome>.broadcast();

  @override
  Stream<CommandLedgerOutcome> get commandOutcomes => _outcomes.stream;

  /// The fake never negotiates a handshake: nothing declared itself
  /// historyFirst (the real declaration path has its own transport tests).
  @override
  bool get serverHistoryFirst => false;

  /// Same for the workflow-run delta capability: the fake subscribes are
  /// synthesized, never wire frames.
  @override
  bool get workflowRunDeltas => false;

  void emitCommandOutcome(CommandLedgerOutcome outcome) => _outcomes.add(outcome);

  /// Programmed failures keyed by the recorded method name; the
  /// noSuchMethod default throws them (a sentinel exercises the suspension
  /// copy branches).
  final Map<String, Object> commandErrors = {};

  /// Strict stopSubagent invocations: (sessionId, {taskId, executionId}).
  /// Kept apart from [calls] because the command carries no positional
  /// payload; the entry-chain test asserts the normalizer drops every raw
  /// stopControl key.
  final List<(String, Map<String, String>)> stopSubagentCalls = [];

  @override
  Future<Map<String, dynamic>> stopSubagent(
    String sessionId, {
    required String taskId,
    required String executionId,
  }) async {
    stopSubagentCalls.add((
      sessionId,
      {'taskId': taskId, 'executionId': executionId},
    ));
    _accept('stopSubagent', [sessionId, taskId, executionId]);
    return const {'status': 'accepted'};
  }

  @override
  Future<String> createSession(
    String workspaceId, {
    String? firstText,
    List<Map<String, dynamic>>? attachments,
    Map<String, dynamic>? config,
    String? runtimeModel,
    List<String>? mcpServers,
    Duration timeout = const Duration(seconds: 90),
  }) async {
    _accept('createSession', [workspaceId, firstText, config]);
    return 'new-s1';
  }

  /// Programmed [sendTextOrQueue] results, dequeued front-first (empty →
  /// `SendTextResult.sent` with the default accepted ack). The chat page
  /// consumes typed results, so send-path tests program at the result
  /// level — e.g. `SendTextResult.queued(item)` with an item from the
  /// gateway's injected replayable queue (queue-bar smoke).
  final List<SendTextResult> sendTextOrQueueResults = [];

  @override
  Future<SendTextResult> sendTextOrQueue(
    String sessionId,
    String text, {
    List<Map<String, dynamic>>? attachments,
    List<Map<String, dynamic>>? conversationQuotes,
    String? heldQueueDisposition,
  }) async {
    _accept('sendTextOrQueue', [
      sessionId,
      text,
      heldQueueDisposition,
      // Appended only when present so every pre-quote call-shape assertion
      // in the suite keeps its three-element form.
      if (conversationQuotes != null) conversationQuotes,
    ]);
    if (sendTextOrQueueResults.isNotEmpty) {
      return sendTextOrQueueResults.removeAt(0);
    }
    return SendTextResult.sent(const {'status': 'accepted'});
  }

  @override
  Future<dynamic> resolveInteraction(
    String sessionId,
    String interactionId, {
    String? optionId,
    String? freeText,
    String? action,
    Map<String, dynamic>? content,
  }) async =>
      _accept('resolveInteraction', [
        sessionId,
        interactionId,
        optionId,
        content,
        // Questions-submit path asserts the explicit accept action.
        action,
      ]);

  /// Programmed `forkAssistant` acks, dequeued front-per-call (empty →
  /// plain accepted). The fork-jump tests program the ack union
  /// `{status, result:{type:'forkAssistant', sessionId}}`; an Exception
  /// entry is thrown (the busy rejection arrives as a thrown
  /// ChannelRpcError, research-emulator.md「busy 之谜」).
  final List<Object?> forkAssistantResults = [];

  @override
  Future<dynamic> forkAssistant(
    String sessionId,
    Map<String, dynamic> target,
  ) async {
    _accept('forkAssistant', [sessionId, target]);
    if (forkAssistantResults.isNotEmpty) {
      final next = forkAssistantResults.removeAt(0);
      if (next is Exception) throw next;
      return next;
    }
    return const {'status': 'accepted'};
  }

  /// Programmed `createSelectionSideSession` answers, dequeued front-per-call
  /// (empty → the default `sess_side`). Entries are sessionId strings; an
  /// Exception entry is thrown. The recorded call carries
  /// `[parentSessionId, firstText, modelSelection]` — the side-chat UI tests
  /// assert the direct-ask wire shape here.
  final List<Object?> createSelectionSideSessionResults = [];

  @override
  Future<String> createSelectionSideSession(
    String parentSessionId, {
    String? firstText,
    Map<String, dynamic>? modelSelection,
    Duration timeout = const Duration(seconds: 60),
  }) async {
    _accept('createSelectionSideSession', [
      parentSessionId,
      firstText,
      modelSelection,
    ]);
    if (createSelectionSideSessionResults.isNotEmpty) {
      final next = createSelectionSideSessionResults.removeAt(0);
      if (next is String) return next;
      // Anything non-String is the failure cue (a thrown StateError — an
      // Error, not an Exception — or any other object).
      throw next ?? StateError('createSelectionSideSession: null answer');
    }
    return 'sess_side';
  }

  @override
  Future<Map<String, dynamic>> attachmentPut(
    String sessionId, {
    required String fileName,
    required String mime,
    required Uint8List bytes,
    void Function(double progress)? onProgress,
    void Function(String uploadId)? onBegin,
  }) async => {'ref': 'r1', 'fileName': fileName, 'mime': mime, 'bytes': 1};

  @override
  Future<({Uint8List bytes, String? mediaType})> attachmentRead(
    String sessionId, {
    required String ref,
  }) async => (bytes: Uint8List(0), mediaType: 'application/octet-stream');

  /// Programmed `backgroundBashOutput` answers, dequeued front-first per
  /// call (empty → a running empty-output answer). [BackgroundBashOutput]
  /// entries are returned; Exception/Error entries are thrown (the
  /// transient-failure probes).
  final List<Object?> backgroundBashOutputResults = [];

  @override
  Future<BackgroundBashOutput> backgroundBashOutput(
    String sessionId, {
    required String workId,
  }) async {
    _accept('backgroundBashOutput', [sessionId, workId]);
    if (backgroundBashOutputResults.isNotEmpty) {
      final next = backgroundBashOutputResults.removeAt(0);
      if (next is Exception) throw next;
      if (next is Error) throw next;
      return next as BackgroundBashOutput;
    }
    return const BackgroundBashOutput(kind: 'output', status: 'running');
  }

  /// Programmed `cancelBackgroundWork` acks, dequeued front-first per call
  /// (empty → plain accepted). The workflow-cancel path programs a
  /// capability-unsupported map here to drive the state latch.
  final List<Object?> cancelBackgroundWorkResults = [];

  @override
  Future<dynamic> cancelBackgroundWork(
    String sessionId,
    String workId,
  ) async {
    _accept('cancelBackgroundWork', [sessionId, workId]);
    if (cancelBackgroundWorkResults.isEmpty) {
      return const {'status': 'accepted'};
    }
    final next = cancelBackgroundWorkResults.removeAt(0);
    if (next is Exception) throw next;
    if (next is Error) throw next;
    return next;
  }

  /// Programmed `rowsRange` answers, dequeued front-first per call
  /// (empty → plain accepted); load-older / management-sheet paging tests.
  final List<Object?> rowsRangeResults = [];

  /// Programmed `resumeWorkflowRun` / `amendWorkflowRunSettings` acks,
  /// dequeued front-first per call (empty → plain accepted). An
  /// Exception/Error entry is thrown; a capability-refusal map exercises
  /// the state-layer latch.
  final List<Object?> resumeWorkflowRunResults = [];
  final List<Object?> amendWorkflowRunSettingsResults = [];

  @override
  Future<Map<String, dynamic>> resumeWorkflowRun(
    String sessionId, {
    required String workId,
    String? name,
  }) async {
    _accept('resumeWorkflowRun', [sessionId, workId, name]);
    if (resumeWorkflowRunResults.isEmpty) {
      return const {'status': 'accepted'};
    }
    final next = resumeWorkflowRunResults.removeAt(0);
    if (next is Exception) throw next;
    if (next is Error) throw next;
    return Map<String, dynamic>.from(next as Map);
  }

  @override
  Future<Map<String, dynamic>> amendWorkflowRunSettings(
    String sessionId, {
    required String workId,
    String? subagentModel,
    int? maxConcurrency,
    bool useSessionModel = false,
  }) async {
    _accept('amendWorkflowRunSettings', [
      sessionId,
      workId,
      subagentModel,
      maxConcurrency,
      useSessionModel,
    ]);
    if (amendWorkflowRunSettingsResults.isEmpty) {
      return const {'status': 'accepted'};
    }
    final next = amendWorkflowRunSettingsResults.removeAt(0);
    if (next is Exception) throw next;
    if (next is Error) throw next;
    return Map<String, dynamic>.from(next as Map);
  }

  /// Programmed workflow fallback reads, dequeued front-first per call
  /// (empty → empty list). List entries are returned; Exception/Error
  /// entries are thrown (the degrade probes).
  final List<Object?> workflowRunsResults = [];
  final List<Object?> workflowRunArtifactsResults = [];

  @override
  Future<List<Map<String, dynamic>>> conversationWorkflowRunsV4(
    String sessionId, {
    int? limit,
  }) async {
    _accept('conversationWorkflowRunsV4', [sessionId, limit]);
    if (workflowRunsResults.isEmpty) return const [];
    final next = workflowRunsResults.removeAt(0);
    if (next is Exception) throw next;
    if (next is Error) throw next;
    return [
      for (final e in next as List)
        if (e is Map) e.cast<String, dynamic>(),
    ];
  }

  @override
  Future<List<Map<String, dynamic>>> conversationWorkflowRunArtifactsV4(
    String sessionId, {
    required String runId,
  }) async {
    _accept('conversationWorkflowRunArtifactsV4', [sessionId, runId]);
    if (workflowRunArtifactsResults.isEmpty) return const [];
    final next = workflowRunArtifactsResults.removeAt(0);
    if (next is Exception) throw next;
    if (next is Error) throw next;
    return [
      for (final e in next as List)
        if (e is Map) e.cast<String, dynamic>(),
    ];
  }

  @override
  Future<dynamic> rowsRange(
    String sessionId, {
    int? beforeRowId,
    int limit = 60,
  }) async {
    _accept('rowsRange', [sessionId, beforeRowId, limit]);
    if (rowsRangeResults.isEmpty) return {'status': 'accepted'};
    return rowsRangeResults.removeAt(0);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (_strictIsOn()) {
      throw UnimplementedError('unexpected ${invocation.memberName}');
    }
    final name = _symbolName(invocation.memberName);
    final args = [...invocation.positionalArguments];
    final error = commandErrors[name];
    if (error != null) {
      _accept(name, args); // record the failed attempt too
      return Future<Map<String, dynamic>>.error(error);
    }
    return Future<Map<String, dynamic>>.value(
      Map<String, dynamic>.from(_accept(name, args) as Map),
    );
  }
}

/// Workspace-file port fake ([WorkspaceContextPort.fileService]): the four
/// typed programming fields tests drive, recorded under the legacy `file*`
/// method names the historical assertions use. A subtype of the real port
/// (ADR-0008 rule i keeps the port as the role member); tests that need
/// scripted reads subclass this (chat_preview_read / file_entry_dispatch).
class RecordingFileServicePort extends FileServicePort {
  RecordingFileServicePort(this.recording) : super((_, __) async => {});

  final RecordingCalls recording;

  /// Programmed file-service answers; defaults are inert (file stat /
  /// zero bytes / empty text / empty range).
  FileStat fileStatResult = const FileStat(type: 'file', size: 0);
  MediaPreview fileReadMediaResult = MediaPreview(bytes: Uint8List(0));
  TextChunk fileReadTextResult = const TextChunk(text: '');
  FileRange fileReadRangeResult = FileRange(bytes: Uint8List(0));

  /// Programmed directory listings (`dir → entries`); a directory absent
  /// from the map answers empty. Recorded under `fileReaddir`.
  Map<String, List<DirEntry>> fileReaddirResult = const {};

  @override
  Future<List<DirEntry>> readdir(String workspacePath, String dir) async {
    recording.accept('fileReaddir', [workspacePath, dir]);
    return fileReaddirResult[dir] ?? const [];
  }

  @override
  Future<FileStat> stat(String workspacePath, String path) async {
    recording.accept('fileStat', [workspacePath, path]);
    return fileStatResult;
  }

  @override
  Future<MediaPreview> readMedia(
    String workspacePath,
    String path, {
    int? maxBytes,
  }) async {
    recording.accept('fileReadMedia', [workspacePath, path, maxBytes]);
    return fileReadMediaResult;
  }

  @override
  Future<TextChunk> readText(
    String workspacePath,
    String path, {
    int offset = 0,
    required int length,
  }) async {
    recording.accept('fileReadText', [workspacePath, path, offset, length]);
    return fileReadTextResult;
  }

  @override
  Future<FileRange> readFileRange(
    String workspacePath,
    String path, {
    required int offset,
    required int length,
  }) async {
    recording.accept('fileReadRange', [workspacePath, path, offset, length]);
    return fileReadRangeResult;
  }
}

/// [SessionLinkPort] fake: live status flags plus the view-state/reconnect
/// recording. [Listenable] via [ChangeNotifier] (banner tests).
class FakeSessionLink extends ChangeNotifier implements SessionLinkPort {
  FakeSessionLink(this.recording);

  final RecordingCalls recording;

  @override
  DeviceStatus status = DeviceStatus.connected;
  @override
  bool kicked = false;
  @override
  String? error;
  @override
  String? remoteUrl =
      'https://zcode.z.ai/remote/v4?sid=abc&hash=xyz&t=123&mid=m1&name=demo';

  /// Optional post-record hook: lets a page test simulate the reconnect
  /// outcome the real suspend + connect produces (kicked/status flips and
  /// the notify that follows).
  Future<void> Function()? onReconnect;

  @override
  void sendViewState({String? taskId}) =>
      recording.accept('sendViewState', [taskId]);

  @override
  Future<void> reconnect() async {
    recording.accept('reconnect');
    await onReconnect?.call();
  }
}

/// [ConversationPort] fake: subscribes answer from a real
/// [ConversationState] fed by hand ([feedSnapshot]); commands are recorded
/// through the shared [RecordingConversationTransport]. [Listenable] via
/// [ChangeNotifier] (queue bar / page merge).
class FakeConversation extends ChangeNotifier implements ConversationPort {
  FakeConversation(this.recording);

  final RecordingCalls recording;

  final ConversationState state = ConversationState();

  /// Session ids handed out by [subscribe] / whose handle was closed
  /// (SubagentFeed refcount checks).
  final List<String> subscribedSessions = [];
  final List<String> closedSessions = [];

  /// When set, [subscribe] throws with it (retry-banner tests).
  Object Function(String method)? failSubscribeWith;

  /// Per-child-session states handed out by [subscribe]; unlisted ids fall
  /// back to the parent [state].
  final Map<String, ConversationState> childStates = {};

  /// Extra snapshot fields merged into every feed (queue, interactions...).
  Map<String, dynamic> snapshotExtra = const {};

  /// Injectable replayable-command queue (set for queue-bar / send-failure
  /// tests; null = pre-3.12.3 desktop, the page must not queue).
  @override
  ReplayableCommandQueue? replayableQueue;

  /// Programmed [ensureDraftWorkspace] verdict + every target the chat page
  /// asked to verify (draft send guard, 2026-10-27). Typed since 2026-10-29:
  /// the page maps the result variant to copy directly.
  WorkspaceOpenResult ensureDraftWorkspaceResult =
      const WorkspaceOpenOpened();

  /// When set, [ensureDraftWorkspace] parks on this future — models the
  /// silent-stall window (bridge jitter) the first send must survive with
  /// a visible progress state.
  Completer<void>? ensureDraftWorkspaceGate;
  final List<String?> ensuredDraftWorkspaces = [];

  /// One persistent transport per fake — programmed answers (e.g.
  /// [rowsRangeResults]) must survive across [conversationCommands]
  /// accesses.
  late final RecordingConversationTransport _commands =
      RecordingConversationTransport(recording.accept, () => recording.strict);

  @override
  ConversationTransport get conversationCommands => _commands;

  /// Recorded strict stopSubagent pairs (entry-chain assertion surface).
  List<(String, Map<String, String>)> get stopSubagentCalls =>
      _commands.stopSubagentCalls;

  /// Lazy `backgroundBashOutputV4` verdict, mirroring [DeviceSession]:
  /// starts true, flips false after a programmed unsupported answer.
  @override
  bool backgroundBashOutputSupported = true;

  @override
  Future<BackgroundBashOutput> readBackgroundBashOutput(
    String sessionId,
    String workId,
  ) async {
    if (!backgroundBashOutputSupported) {
      return const BackgroundBashOutput(kind: 'unsupported');
    }
    final res = await _commands.backgroundBashOutput(
      sessionId,
      workId: workId,
    );
    if (res.isUnsupported && backgroundBashOutputSupported) {
      backgroundBashOutputSupported = false;
      notifyListeners();
    }
    return res;
  }

  /// Programmed [ConversationTransport.backgroundBashOutput] answers.
  List<Object?> get backgroundBashOutputResults =>
      _commands.backgroundBashOutputResults;

  /// Programmed workflow-control acks / fallback reads (dequeued
  /// front-first by the shared recording transport).
  List<Object?> get cancelBackgroundWorkResults =>
      _commands.cancelBackgroundWorkResults;
  List<Object?> get resumeWorkflowRunResults =>
      _commands.resumeWorkflowRunResults;
  List<Object?> get amendWorkflowRunSettingsResults =>
      _commands.amendWorkflowRunSettingsResults;
  List<Object?> get workflowRunsResults => _commands.workflowRunsResults;
  List<Object?> get workflowRunArtifactsResults =>
      _commands.workflowRunArtifactsResults;

  /// Workflow-control capability latches, mirroring [DeviceSession]: start
  /// true, flip false after a programmed capability-unsupported ack (the
  /// shared transport fake must answer that pair to drive them).
  @override
  bool workflowCancelSupported = true;
  @override
  bool workflowResumeSupported = true;
  @override
  bool workflowAmendSettingsSupported = true;

  static const Map<String, dynamic> _workflowRefusal = {
    'status': 'rejected',
    'reasonCode': commandCapabilityUnsupportedReasonCode,
  };

  /// The shared latch step: a capability refusal flips [set] once and
  /// notifies, exactly like [DeviceSession]; business rejections pass
  /// through untouched.
  void _latchWorkflow(
    Map<String, dynamic> ack,
    bool enabled, {
    required void Function() disable,
  }) {
    if (!enabled || !isCapabilityUnsupportedAck(ack)) return;
    disable();
    notifyListeners();
  }

  @override
  Future<Map<String, dynamic>> cancelWorkflowRun(
    String sessionId, {
    required String workId,
  }) async {
    if (!workflowCancelSupported) return _workflowRefusal;
    final res = await _commands.cancelBackgroundWork(sessionId, workId);
    final ack = res is Map
        ? res.cast<String, dynamic>()
        : const <String, dynamic>{};
    _latchWorkflow(
      ack,
      workflowCancelSupported,
      disable: () => workflowCancelSupported = false,
    );
    return ack;
  }

  @override
  Future<Map<String, dynamic>> resumeWorkflowRun(
    String sessionId, {
    required String workId,
    String? name,
  }) async {
    if (!workflowResumeSupported) return _workflowRefusal;
    final ack = await _commands.resumeWorkflowRun(
      sessionId,
      workId: workId,
      name: name,
    );
    _latchWorkflow(
      ack,
      workflowResumeSupported,
      disable: () => workflowResumeSupported = false,
    );
    return ack;
  }

  @override
  Future<Map<String, dynamic>> amendWorkflowRunSettings(
    String sessionId, {
    required String workId,
    String? subagentModel,
    int? maxConcurrency,
    bool useSessionModel = false,
  }) async {
    if (!workflowAmendSettingsSupported) return _workflowRefusal;
    final ack = await _commands.amendWorkflowRunSettings(
      sessionId,
      workId: workId,
      subagentModel: subagentModel,
      maxConcurrency: maxConcurrency,
      useSessionModel: useSessionModel,
    );
    _latchWorkflow(
      ack,
      workflowAmendSettingsSupported,
      disable: () => workflowAmendSettingsSupported = false,
    );
    return ack;
  }

  @override
  Future<List<Map<String, dynamic>>> fetchWorkflowRuns(
    String sessionId, {
    int? limit,
  }) async {
    try {
      return await _commands.conversationWorkflowRunsV4(
        sessionId,
        limit: limit,
      );
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<List<Map<String, dynamic>>> fetchWorkflowRunArtifacts(
    String sessionId, {
    required String runId,
  }) async {
    try {
      return await _commands.conversationWorkflowRunArtifactsV4(
        sessionId,
        runId: runId,
      );
    } catch (_) {
      return const [];
    }
  }

  /// Programmed `conversationRowsRangeV4` answers, dequeued front-first per
  /// call (empty → plain accepted); load-older / management-sheet paging
  /// tests program this on the gateway.
  List<Object?> get rowsRangeResults => _commands.rowsRangeResults;

  /// Programmed [ConversationTransport.sendTextOrQueue] results — send-path
  /// tests program at the result level.
  List<SendTextResult> get sendTextOrQueueResults =>
      _commands.sendTextOrQueueResults;

  /// Emits a ledger terminal settlement through the shared recording
  /// transport (the page's suspension chip listens to it).
  void emitCommandOutcome(CommandLedgerOutcome outcome) =>
      _commands.emitCommandOutcome(outcome);

  /// Programmed command failures keyed by the recorded method name.
  Map<String, Object> get commandErrors => _commands.commandErrors;

  /// Programmed [ConversationTransport.forkAssistant] acks — fork-jump
  /// tests program at the ack level.
  List<Object?> get forkAssistantResults => _commands.forkAssistantResults;

  /// Programmed [ConversationTransport.createSelectionSideSession] answers —
  /// side-chat tests program sessionId strings (or Exceptions) here.
  List<Object?> get createSelectionSideSessionResults =>
      _commands.createSelectionSideSessionResults;

  /// Feeds a snapshot frame into [state] — the real ConversationState
  /// frame-injection mechanism (through-the-interface test quality).
  void feedSnapshot(
    List<Map<String, dynamic>> rows, {
    int? firstRowId,
    int? totalCount,
  }) {
    state.applyFrame({
      'toSeq': state.seq + 1,
      'payload': {
        'kind': 'snapshot',
        'snapshot': {
          'sessionId': 's1',
          'logEpoch': 'e1',
          'revision': 3,
          'rows': {
            'window': rows,
            'totalCount': totalCount ?? rows.length,
            'firstRowId': firstRowId,
          },
          ...snapshotExtra,
        },
      },
    }, onGap: () => fail('unexpected gap'));
  }

  @override
  Future<ChatHandle> subscribe(String sessionId) async {
    subscribedSessions.add(sessionId);
    final fail = failSubscribeWith;
    if (fail != null) throw fail('subscribe');
    final handle = ChatHandle(
      state: childStates[sessionId] ?? state,
      // Orphan simulation (11-08 session restore): [revoke] marks this
      // session as host-revoked, exactly what a workspace switch does to a
      // preserved page's handle.
      revoked: () => revokedSessions.contains(sessionId),
      close: () async {
        _sessionHandles.remove(sessionId);
        closedSessions.add(sessionId);
      },
    );
    _sessionHandles[sessionId] = handle;
    return handle;
  }

  /// The LIVE subscription handle per sessionId (subscribe-set), so
  /// [forceResubscribe] can dispose it exactly like the host does.
  final Map<String, ChatHandle> _sessionHandles = {};

  /// Session ids whose live handle reads `isRevoked` (the page's orphan
  /// check). [revoke] is the host-side workspace-switch simulation.
  final Set<String> revokedSessions = {};

  void revoke(String sessionId) {
    revokedSessions.add(sessionId);
    notifyListeners();
  }

  /// Every [forceResubscribe] call as (sessionId, retryInitialization) —
  /// the historyFirst retry / restart tests assert the attemptId comes
  /// through VERBATIM. The answer is a fresh handle over a fresh state
  /// (never the cached one), and the OLD handle's `close` runs first (a
  /// dispose simulation, recorded in [closedSessions]).
  final List<(String, String?)> forceResubscribes = [];
  final Map<String, ChatHandle> _forcedHandles = {};

  /// When set, [forceResubscribe] throws with it.
  Object Function(String method)? failForceResubscribeWith;

  /// When non-null, [forceResubscribe] parks on it after recording the call
  /// — the in-flight window a page's re-entrancy guard is asserted against.
  Future<void>? forceResubscribeGate;

  /// The state a forced re-subscribe answers with; defaults to a fresh
  /// [ConversationState] per call so a test can hold the old and new apart.
  final ConversationState forcedResumeState = ConversationState();

  /// Whether [forceResubscribe] answers [forcedResumeState] or a fresh one.
  bool forceResubscribeReusesState = false;

  @override
  Future<ChatHandle> forceResubscribe(
    String sessionId, {
    String? retryInitialization,
  }) async {
    forceResubscribes.add((sessionId, retryInitialization));
    final fail = failForceResubscribeWith;
    if (fail != null) throw fail('forceResubscribe');
    final gate = forceResubscribeGate;
    if (gate != null) await gate;
    // The host removes and disposes the old subscription before subscribing
    // anew — the plain-subscribe handle included.
    final previous = _forcedHandles.remove(sessionId) ??
        _sessionHandles.remove(sessionId);
    if (previous != null) await previous.close();
    final handle = ChatHandle(
      state: forceResubscribeReusesState
          ? forcedResumeState
          : ConversationState(),
      close: () async {
        _forcedHandles.remove(sessionId);
        closedSessions.add(sessionId);
      },
    );
    _forcedHandles[sessionId] = handle;
    return handle;
  }

  /// Lazy `restartSessionRuntime` verdict, mirroring [DeviceSession]:
  /// starts true, flips false after one programmed unsupported answer.
  @override
  bool sessionRestartSupported = true;

  /// Programmed [restartSessionRuntime] outcomes, dequeued front-first per
  /// call; an Exception entry is thrown (an unsupported verdict latches
  /// [sessionRestartSupported] false exactly like the session does).
  final List<Object?> restartSessionResults = [];
  final List<String> restartedSessions = [];

  /// When non-null, [restartSessionRuntime] parks on it after recording the
  /// call — the in-flight window of the restart menu's disabled state.
  Future<void>? restartSessionGate;

  @override
  Future<void> restartSessionRuntime(String sessionId) async {
    restartedSessions.add(sessionId);
    if (!sessionRestartSupported) {
      throw const SessionRestartUnsupportedException();
    }
    final gate = restartSessionGate;
    if (gate != null) await gate;
    if (restartSessionResults.isNotEmpty) {
      final next = restartSessionResults.removeAt(0);
      if (next is Exception) {
        if (next is SessionRestartUnsupportedException) {
          sessionRestartSupported = false;
        }
        throw next;
      }
    }
  }

  @override
  Future<WorkspaceOpenResult> ensureDraftWorkspace(
      String? workspacePath) async {
    ensuredDraftWorkspaces.add(workspacePath);
    final gate = ensureDraftWorkspaceGate;
    if (gate != null) await gate.future;
    return ensureDraftWorkspaceResult;
  }

  /// Orphan-resume recording (11-08 session restore). Every call is
  /// recorded in [resumedSessions]; the answer comes from
  /// [resumeSessionResults] (dequeued front-first) or, when empty, a fresh
  /// handle over [resumeState] (created lazily per call so a test can hold
  /// the old and the new one apart).
  final List<String> resumedSessions = [];
  final List<FutureOr<ChatHandle> Function()> resumeSessionResults = [];

  /// Gate the resume parks on — models the open/subscribe window the send
  /// guard must absorb.
  Completer<void>? resumeSessionGate;

  /// The state handed out by the default resume answer (fresh per call when
  /// a test wants a distinct one they should programme [resumeSessionResults]).
  final ConversationState resumeState = ConversationState();

  @override
  Future<ChatHandle> resumeSessionOnReturn(String sessionId) async {
    resumedSessions.add(sessionId);
    final gate = resumeSessionGate;
    if (gate != null) await gate.future;
    if (resumeSessionResults.isNotEmpty) {
      return await resumeSessionResults.removeAt(0)();
    }
    return ChatHandle(
      state: resumeState,
      close: () async => closedSessions.add(sessionId),
    );
  }
}

/// [TaskMetaPort] fake: records every command and answers accepted (the
/// historical noSuchMethod default, made explicit).
class FakeTaskMeta implements TaskMetaPort {
  FakeTaskMeta(this.recording);

  final RecordingCalls recording;

  /// Programmed [deleteTask] acks, dequeued front-per-call (empty → plain
  /// accepted). An Exception/Error entry is thrown — the registry-resolve
  /// failure arrives as a thrown ChannelRpcError (`matches=0` shape).
  final List<Object?> deleteTaskResults = [];

  /// Programmed [taskDisplayStatus] answers keyed by sessionId
  /// (shell-session error card tests); unlisted ids = lookup miss → null.
  final Map<String, String> taskDisplayStatuses = {};

  /// Programmed [taskLastError] answers keyed by sessionId (chat error
  /// preview / detail sheet tests); unlisted ids = row carries no error.
  /// Values keep the wire shape (`{message, code?, traceId?,
  /// attribution?}`) — the page reads keys, never a normalized object.
  final Map<String, Map<String, dynamic>> taskLastErrors = {};

  /// Every [anchorCreatedTask] call as (sessionId, workspacePathOrKey) —
  /// the create-time home anchor (design 11-01 §1).
  final List<(String, String?)> anchoredCreatedTasks = [];

  /// Every [refreshTaskOverview] call (design 11-01 §2 dual triggers).
  int overviewRefreshes = 0;

  /// `bypassThrottle` flag of every [refreshTaskOverview] call, in order —
  /// the two user-action triggers must bypass, the cadence must not.
  final List<bool> overviewRefreshBypasses = [];

  @override
  void anchorCreatedTask(String sessionId, String? workspacePathOrKey) {
    anchoredCreatedTasks.add((sessionId, workspacePathOrKey));
    recording.accept('anchorCreatedTask', [sessionId, workspacePathOrKey]);
  }

  @override
  Future<void> refreshTaskOverview({bool bypassThrottle = false}) async {
    overviewRefreshes += 1;
    overviewRefreshBypasses.add(bypassThrottle);
    recording.accept('refreshTaskOverview', [bypassThrottle]);
  }

  @override
  Future<dynamic> renameTask(String sessionId, String title) async =>
      recording.accept('renameTask', [sessionId, title]);

  @override
  Future<dynamic> setTaskPinned(String sessionId, bool pinned) async =>
      recording.accept('setTaskPinned', [sessionId, pinned]);

  @override
  Future<dynamic> setTaskArchived(String sessionId, bool archived) async =>
      recording.accept('setTaskArchived', [sessionId, archived]);

  @override
  Future<dynamic> setTaskUnread(String sessionId, bool unread) async =>
      recording.accept('setTaskUnread', [sessionId, unread]);

  @override
  Future<dynamic> taskNativeSessionLogFile(String sessionId) async =>
      recording.accept('taskNativeSessionLogFile', [sessionId]);

  @override
  Future<dynamic> deleteTask(String sessionId) async {
    recording.accept('deleteTask', [sessionId]);
    if (deleteTaskResults.isNotEmpty) {
      final next = deleteTaskResults.removeAt(0);
      if (next is Exception) throw next;
      if (next is Error) throw next;
      return next;
    }
    return const {'status': 'accepted'};
  }

  @override
  String? taskDisplayStatus(String sessionId) =>
      taskDisplayStatuses[sessionId];

  @override
  Map<String, dynamic>? taskLastError(String sessionId) =>
      taskLastErrors[sessionId];
}

/// [WorkspaceContextPort] fake: ids/paths, the draft store, workspace prep,
/// the catalogs and @-mention sources, plus the real
/// [RecordingFileServicePort]. [mentionSkills] is parity-retained.
class FakeWorkspaceContext implements WorkspaceContextPort {
  FakeWorkspaceContext(this.recording);

  final RecordingCalls recording;

  @override
  String? chatWorkspaceId = 'ws-1';
  @override
  String? workspacePath = '/repo/app';

  /// Composer-draft store (design 10-20): default is a detached instance
  /// (no attachment root, SharedPreferences swallowed) — tests that care
  /// assign their own with mock prefs + a temp dir.
  @override
  ChatDraftStore chatDraftStore = ChatDraftStore(deviceId: 'rec');

  /// Programmed [modelProviderCatalog] fallback catalog (the chat config
  /// sheet's model-provider fallback, PRD 09-19); empty default keeps the
  /// sheet's degraded text.
  List<Map<String, dynamic>> modelProviderCatalogResult = const [];
  int modelProviderCatalogCalls = 0;

  /// Programmed [entitledProviderIds] answer. Null (default) = the
  /// provider-settings view is unreachable, so the model sheet shows
  /// every group — the pre-filter behavior all earlier sheet tests assume.
  Set<String>? entitledProviderIdsResult;

  /// Thrown by [entitledProviderIds] when set (the page must degrade to no
  /// filtering, PRD 10-24 §3).
  Object? entitledProviderIdsError;
  int entitledProviderIdsCalls = 0;

  /// Programmed [searchWorkspaceFiles] answer; a non-null
  /// [searchWorkspaceFilesError] is thrown (the unreachable verdict the
  /// add-context panel hides the file section on).
  List<Map<String, dynamic>> searchWorkspaceFilesResult = const [];
  Object? searchWorkspaceFilesError;

  /// Programmed [workspaceFilesReachable] verdict.
  bool workspaceFilesReachableResult = true;

  List<Map<String, dynamic>> mentionSubagentsResult = const [];
  List<Map<String, dynamic>> mentionSkillsResult = const [];
  List<({String id, String title})> mentionSessionsResult = const [];

  @override
  late FileServicePort fileService = RecordingFileServicePort(recording);

  @override
  Future<WorkspacePrep> prepareWorkspace() async =>
      WorkspacePrep.fromMap(const {
        'configOptions': [
          {
            'id': 'model',
            'name': '模型',
            'currentValue': 'builtin/glm-5.2',
            'options': [
              {'value': 'builtin/glm-5.2', 'name': 'GLM-5.2'},
              {'value': 'builtin/glm-5.2-air', 'name': 'GLM-5.2 Air'},
            ],
          },
          {
            'id': 'thought_level',
            'name': '思考等级',
            'currentValue': 'enabled',
            'options': [
              {'value': 'enabled', 'name': '开启'},
              {'value': 'off', 'name': '关闭'},
            ],
          },
        ],
        'slashCommands': [
          {'name': 'compact', 'description': '压缩上下文'},
        ],
      });

  @override
  Future<List<SkillEntry>> skills() async => const [];

  @override
  Future<List<Map<String, dynamic>>> modelProviderCatalog() async {
    modelProviderCatalogCalls++;
    return modelProviderCatalogResult;
  }

  @override
  Future<Set<String>?> entitledProviderIds() async {
    entitledProviderIdsCalls++;
    final err = entitledProviderIdsError;
    if (err != null) throw err;
    return entitledProviderIdsResult;
  }

  @override
  Future<List<Map<String, dynamic>>> searchWorkspaceFiles(
    String query, {
    int limit = 50,
  }) async {
    recording.accept('searchWorkspaceFiles', [query, limit]);
    final err = searchWorkspaceFilesError;
    if (err != null) throw err;
    return searchWorkspaceFilesResult;
  }

  @override
  Future<bool> workspaceFilesReachable() async {
    recording.accept('workspaceFilesReachable', const []);
    return workspaceFilesReachableResult;
  }

  @override
  Future<List<Map<String, dynamic>>> mentionSkills() async =>
      mentionSkillsResult;

  @override
  Future<List<Map<String, dynamic>>> mentionSubagents() async =>
      mentionSubagentsResult;

  @override
  List<({String id, String title})> mentionSessions() =>
      mentionSessionsResult;
}

/// [SessionTruthPort] fake: the tombstone / missing-session sets the chat
/// page writes and reads. [Listenable] via [ChangeNotifier] (banner
/// rebuilds).
class FakeSessionTruth extends ChangeNotifier implements SessionTruthPort {
  FakeSessionTruth(this.recording);

  final RecordingCalls recording;

  /// Cross-terminal deletion tombstones (10-06).
  final Set<String> deletedSessionIds = {};

  /// Ids handed to [forgetDeletedSession] (the page's dispose recovery).
  final List<String> forgottenSessions = [];

  /// Authoritative subscribe refusals (10-11 sessionNotFound terminal).
  final Set<String> missingSessionIds = {};

  /// Ids handed to [forgetMissingSession] (the page's dispose recovery).
  final List<String> forgottenMissingSessions = [];

  @override
  bool isSessionDeleted(String sessionId) =>
      deletedSessionIds.contains(sessionId);

  @override
  void forgetDeletedSession(String sessionId) {
    forgottenSessions.add(sessionId);
    deletedSessionIds.remove(sessionId);
  }

  @override
  bool isSessionMissing(String sessionId) =>
      missingSessionIds.contains(sessionId);

  @override
  void forgetMissingSession(String sessionId) {
    forgottenMissingSessions.add(sessionId);
    missingSessionIds.remove(sessionId);
  }
}

/// [GitAccessPort] fake: the real [GitPort] over a recording call.
class FakeGitAccess implements GitAccessPort {
  FakeGitAccess(this.recording);

  final RecordingCalls recording;

  /// Optional per-method handler for the git port; null falls back to the
  /// inert defaults below (not-repository verdict → the Git group hides).
  Object? Function(String method, List<Object?> args)? gitCallHandler;

  /// Every (method, args) the git port sent — the Git group tests assert
  /// the probed candidate name and the write calls here.
  final List<(String, List<Object?>)> gitCalls = [];

  @override
  late final GitPort git = GitPort((method, args) async {
    gitCalls.add((method, args));
    final handler = gitCallHandler;
    if (handler != null) return handler(method, args);
    return switch (method) {
      'getRepositorySummary' ||
      'getWorkspaceRepositoryInfo' =>
        <String, Object?>{'kind': 'not-repository', 'isGitAvailable': true},
      'getChanges' || 'getStatus' => <Object?>[],
      'getLocalBranches' || 'listLocalBranches' => <String, Object?>{
          'branches': <Object?>[],
          'currentBranchName': null,
        },
      'refresh' => <String, Object?>{'summary': null},
      'getIdentity' => <String, Object?>{'userName': null, 'userEmail': null},
      _ => <String, Object?>{},
    };
  });
}

/// [QuotaAccessPort] fake: the entitlement snapshot programming plus a real
/// [QuotaResetController] over the internal [QuotaResetGateway] fake
/// (same wiring as the historical recording gateway).
class FakeQuotaAccess implements QuotaAccessPort, QuotaResetGateway {
  FakeQuotaAccess(this.recording);

  final RecordingCalls recording;

  /// Plan-quota snapshot programming. Default hides quota data
  /// (notConfigured → no data in the chat).
  EntitlementView entitlementResult =
      const EntitlementView(phase: EntitlementPhase.notConfigured);
  int entitlementCalls = 0;

  /// Raw `getCodingPlanResetStatus` answer (null → no usable data); use
  /// failures throw [useQuotaError].
  Map<String, dynamic>? quotaStatusResult;
  int quotaStatusCalls = 0;
  Object? useQuotaError;
  final List<(String, String?, String)> useQuotaCalls = [];

  late final _FakeQuotaResetGateway _resetGateway =
      _FakeQuotaResetGateway(this);

  @override
  late final QuotaResetController quotaResetController =
      QuotaResetController(gateway: _resetGateway);

  @override
  Future<Object?> quotaResetStatus({bool force = false}) =>
      _resetGateway.quotaResetStatus(force: force);

  @override
  Future<void> useQuotaReset(
    String resetType,
    String idempotencyKey, {
    String? preferredProviderId,
  }) =>
      _resetGateway.useQuotaReset(
        resetType,
        idempotencyKey,
        preferredProviderId: preferredProviderId,
      );

  @override
  Future<Object?> requestResetOpportunity(
    String idempotencyKey, {
    String? preferredProviderId,
  }) =>
      _resetGateway.requestResetOpportunity(
        idempotencyKey,
        preferredProviderId: preferredProviderId,
      );

  @override
  Future<EntitlementView> entitlementSnapshot({bool force = false}) async {
    entitlementCalls++;
    // Like the real session's entitlementSnapshot: the reset scope rides
    // the snapshot, injected by the gateway itself (design Q2a).
    quotaResetController.updateScope(entitlementResult.resetScopeProviderId);
    return entitlementResult;
  }
}

/// The internal [QuotaResetGateway] behind [FakeQuotaAccess]'s real
/// [QuotaResetController].
class _FakeQuotaResetGateway implements QuotaResetGateway {
  _FakeQuotaResetGateway(this.owner);

  final FakeQuotaAccess owner;

  @override
  Future<EntitlementView> entitlementSnapshot({bool force = false}) =>
      owner.entitlementSnapshot(force: force);

  @override
  Future<Object?> quotaResetStatus({bool force = false}) async {
    owner.quotaStatusCalls++;
    return owner.quotaStatusResult;
  }

  @override
  Future<void> useQuotaReset(
    String resetType,
    String idempotencyKey, {
    String? preferredProviderId,
  }) async {
    owner.useQuotaCalls.add((resetType, preferredProviderId, idempotencyKey));
    final err = owner.useQuotaError;
    if (err != null) throw err;
  }

  @override
  Future<Object?> requestResetOpportunity(
    String idempotencyKey, {
    String? preferredProviderId,
  }) async {
    // The chat fakes never inject a plan pair, so the controller never
    // probes; answer the plain non-grant shape if something starts one.
    return const {'granted': false};
  }
}

/// Full-page fake: composes the seven role fakes behind the page boundary
/// ([ChatPageHost]) and keeps the historical programming surface (field
/// names + behavior) so existing page tests are unchanged. Extends
/// [ChangeNotifier] so the page's page-level listeners work.
///
/// [strict] flips the default for recorded commands: unexpected command
/// members throw. ONLY for negative assertions ("no command must be sent");
/// opt in explicitly and name the test with a `[strict]` prefix.
class ChatGatewayBundle extends ChangeNotifier
    implements ChatPageHost, QuotaResetGateway {
  ChatGatewayBundle() {
    link = FakeSessionLink(_recording);
    conversation = FakeConversation(_recording);
    taskMeta = FakeTaskMeta(_recording);
    workspaceContext = FakeWorkspaceContext(_recording);
    workspaceContext.fileService = RecordingFileServicePort(_recording);
    truth = FakeSessionTruth(_recording);
    gitAccess = FakeGitAccess(_recording);
    quota = FakeQuotaAccess(_recording);
  }

  final RecordingCalls _recording = RecordingCalls();

  /// The shared recorder — custom ports/transports created in tests splice
  /// into the same call stream.
  RecordingCalls get recording => _recording;

  late final FakeSessionLink link;
  late final FakeConversation conversation;
  late final FakeTaskMeta taskMeta;
  late final FakeWorkspaceContext workspaceContext;
  late final FakeSessionTruth truth;
  late final FakeGitAccess gitAccess;
  late final FakeQuotaAccess quota;

  // ------------------------------------------------------------ recording

  /// Every recorded call as (method, positionalArgs) — one stream across
  /// all roles.
  List<(String, List<Object?>)> get calls => _recording.calls;

  /// Strict mode — see the class doc. Do not flip in assertion tests.
  bool get strict => _recording.strict;
  set strict(bool value) => _recording.strict = value;

  // --------------------------------------------------------- link surface

  @override
  DeviceStatus get status => link.status;
  set status(DeviceStatus value) => link.status = value;

  @override
  bool get kicked => link.kicked;
  set kicked(bool value) => link.kicked = value;

  @override
  String? get error => link.error;
  set error(String? value) => link.error = value;

  @override
  String? get remoteUrl => link.remoteUrl;
  set remoteUrl(String? value) => link.remoteUrl = value;

  @override
  void sendViewState({String? taskId}) => link.sendViewState(taskId: taskId);

  @override
  Future<void> reconnect() => link.reconnect();

  // ------------------------------------------------- conversation surface

  @override
  ConversationCommands get conversationCommands =>
      conversation.conversationCommands;

  @override
  bool get backgroundBashOutputSupported =>
      conversation.backgroundBashOutputSupported;
  set backgroundBashOutputSupported(bool value) =>
      conversation.backgroundBashOutputSupported = value;

  @override
  Future<BackgroundBashOutput> readBackgroundBashOutput(
    String sessionId,
    String workId,
  ) async {
    final wasSupported = conversation.backgroundBashOutputSupported;
    final res = await conversation.readBackgroundBashOutput(sessionId, workId);
    if (wasSupported && !conversation.backgroundBashOutputSupported) {
      notifyListeners();
    }
    return res;
  }

  List<Object?> get backgroundBashOutputResults =>
      conversation.backgroundBashOutputResults;

  @override
  bool get workflowCancelSupported => conversation.workflowCancelSupported;
  set workflowCancelSupported(bool value) =>
      conversation.workflowCancelSupported = value;

  @override
  bool get workflowResumeSupported => conversation.workflowResumeSupported;
  set workflowResumeSupported(bool value) =>
      conversation.workflowResumeSupported = value;

  @override
  bool get workflowAmendSettingsSupported =>
      conversation.workflowAmendSettingsSupported;
  set workflowAmendSettingsSupported(bool value) =>
      conversation.workflowAmendSettingsSupported = value;

  @override
  Future<Map<String, dynamic>> cancelWorkflowRun(
    String sessionId, {
    required String workId,
  }) {
    final wasSupported = conversation.workflowCancelSupported;
    return conversation
        .cancelWorkflowRun(sessionId, workId: workId)
        .then((ack) {
      if (wasSupported && !conversation.workflowCancelSupported) {
        notifyListeners();
      }
      return ack;
    });
  }

  @override
  Future<Map<String, dynamic>> resumeWorkflowRun(
    String sessionId, {
    required String workId,
    String? name,
  }) {
    final wasSupported = conversation.workflowResumeSupported;
    return conversation
        .resumeWorkflowRun(sessionId, workId: workId, name: name)
        .then((ack) {
      if (wasSupported && !conversation.workflowResumeSupported) {
        notifyListeners();
      }
      return ack;
    });
  }

  @override
  Future<Map<String, dynamic>> amendWorkflowRunSettings(
    String sessionId, {
    required String workId,
    String? subagentModel,
    int? maxConcurrency,
    bool useSessionModel = false,
  }) {
    final wasSupported = conversation.workflowAmendSettingsSupported;
    return conversation
        .amendWorkflowRunSettings(
          sessionId,
          workId: workId,
          subagentModel: subagentModel,
          maxConcurrency: maxConcurrency,
          useSessionModel: useSessionModel,
        )
        .then((ack) {
      if (wasSupported && !conversation.workflowAmendSettingsSupported) {
        notifyListeners();
      }
      return ack;
    });
  }

  @override
  Future<List<Map<String, dynamic>>> fetchWorkflowRuns(
    String sessionId, {
    int? limit,
  }) =>
      conversation.fetchWorkflowRuns(sessionId, limit: limit);

  @override
  Future<List<Map<String, dynamic>>> fetchWorkflowRunArtifacts(
    String sessionId, {
    required String runId,
  }) =>
      conversation.fetchWorkflowRunArtifacts(sessionId, runId: runId);

  List<Object?> get resumeWorkflowRunResults =>
      conversation.resumeWorkflowRunResults;
  List<Object?> get amendWorkflowRunSettingsResults =>
      conversation.amendWorkflowRunSettingsResults;
  List<Object?> get workflowRunsResults => conversation.workflowRunsResults;
  List<Object?> get workflowRunArtifactsResults =>
      conversation.workflowRunArtifactsResults;
  List<Object?> get cancelBackgroundWorkResults =>
      conversation.cancelBackgroundWorkResults;

  /// Ledger terminal settlements for the suspension-chip tests.
  void emitCommandOutcome(CommandLedgerOutcome outcome) =>
      conversation.emitCommandOutcome(outcome);

  @override
  ReplayableCommandQueue? get replayableQueue => conversation.replayableQueue;
  set replayableQueue(ReplayableCommandQueue? value) =>
      conversation.replayableQueue = value;

  @override
  Future<ChatHandle> subscribe(String sessionId) =>
      conversation.subscribe(sessionId);

  @override
  Future<WorkspaceOpenResult> ensureDraftWorkspace(String? workspacePath) =>
      conversation.ensureDraftWorkspace(workspacePath);

  @override
  Future<ChatHandle> resumeSessionOnReturn(String sessionId) =>
      conversation.resumeSessionOnReturn(sessionId);

  @override
  Future<ChatHandle> forceResubscribe(
    String sessionId, {
    String? retryInitialization,
  }) =>
      conversation.forceResubscribe(
        sessionId,
        retryInitialization: retryInitialization,
      );

  List<(String, String?)> get forceResubscribes =>
      conversation.forceResubscribes;
  ConversationState get forcedResumeState => conversation.forcedResumeState;
  Object Function(String method)? get failForceResubscribeWith =>
      conversation.failForceResubscribeWith;
  set failForceResubscribeWith(Object Function(String method)? value) =>
      conversation.failForceResubscribeWith = value;

  @override
  bool get sessionRestartSupported => conversation.sessionRestartSupported;
  set sessionRestartSupported(bool value) =>
      conversation.sessionRestartSupported = value;

  @override
  Future<void> restartSessionRuntime(String sessionId) =>
      conversation.restartSessionRuntime(sessionId);

  List<Object?> get restartSessionResults => conversation.restartSessionResults;
  List<String> get restartedSessions => conversation.restartedSessions;

  List<String> get resumedSessions => conversation.resumedSessions;
  List<FutureOr<ChatHandle> Function()> get resumeSessionResults =>
      conversation.resumeSessionResults;
  ConversationState get resumeState => conversation.resumeState;

  Completer<void>? get resumeSessionGate => conversation.resumeSessionGate;
  set resumeSessionGate(Completer<void>? value) =>
      conversation.resumeSessionGate = value;

  Set<String> get revokedSessions => conversation.revokedSessions;

  /// The host-side revoke simulation: marks the session's live handle as
  /// orphaned AND notifies the bundle (production revokes notify the host,
  /// which is what wakes a visible page's orphan check).
  void revoke(String sessionId) {
    conversation.revokedSessions.add(sessionId);
    notifyListeners();
  }

  ConversationState get state => conversation.state;

  Map<String, dynamic> get snapshotExtra => conversation.snapshotExtra;
  set snapshotExtra(Map<String, dynamic> value) =>
      conversation.snapshotExtra = value;

  List<String> get subscribedSessions => conversation.subscribedSessions;
  List<String> get closedSessions => conversation.closedSessions;

  Object Function(String method)? get failSubscribeWith =>
      conversation.failSubscribeWith;
  set failSubscribeWith(Object Function(String method)? value) =>
      conversation.failSubscribeWith = value;

  Map<String, ConversationState> get childStates => conversation.childStates;

  void feedSnapshot(
    List<Map<String, dynamic>> rows, {
    int? firstRowId,
    int? totalCount,
  }) =>
      conversation.feedSnapshot(
        rows,
        firstRowId: firstRowId,
        totalCount: totalCount,
      );

  List<Object?> get rowsRangeResults => conversation.rowsRangeResults;
  List<SendTextResult> get sendTextOrQueueResults =>
      conversation.sendTextOrQueueResults;
  List<Object?> get forkAssistantResults => conversation.forkAssistantResults;
  List<Object?> get createSelectionSideSessionResults =>
      conversation.createSelectionSideSessionResults;

  WorkspaceOpenResult get ensureDraftWorkspaceResult =>
      conversation.ensureDraftWorkspaceResult;
  set ensureDraftWorkspaceResult(WorkspaceOpenResult value) =>
      conversation.ensureDraftWorkspaceResult = value;

  Completer<void>? get ensureDraftWorkspaceGate =>
      conversation.ensureDraftWorkspaceGate;
  set ensureDraftWorkspaceGate(Completer<void>? value) =>
      conversation.ensureDraftWorkspaceGate = value;

  List<String?> get ensuredDraftWorkspaces => conversation.ensuredDraftWorkspaces;

  // ----------------------------------------------------- task-meta surface

  @override
  Future<dynamic> renameTask(String sessionId, String title) =>
      taskMeta.renameTask(sessionId, title);

  @override
  Future<dynamic> setTaskPinned(String sessionId, bool pinned) =>
      taskMeta.setTaskPinned(sessionId, pinned);

  @override
  Future<dynamic> setTaskArchived(String sessionId, bool archived) =>
      taskMeta.setTaskArchived(sessionId, archived);

  @override
  Future<dynamic> setTaskUnread(String sessionId, bool unread) =>
      taskMeta.setTaskUnread(sessionId, unread);

  @override
  Future<dynamic> taskNativeSessionLogFile(String sessionId) =>
      taskMeta.taskNativeSessionLogFile(sessionId);

  @override
  Future<dynamic> deleteTask(String sessionId) =>
      taskMeta.deleteTask(sessionId);

  @override
  String? taskDisplayStatus(String sessionId) =>
      taskMeta.taskDisplayStatus(sessionId);

  @override
  Map<String, dynamic>? taskLastError(String sessionId) =>
      taskMeta.taskLastError(sessionId);

  @override
  void anchorCreatedTask(String sessionId, String? workspacePathOrKey) =>
      taskMeta.anchorCreatedTask(sessionId, workspacePathOrKey);

  @override
  Future<void> refreshTaskOverview({bool bypassThrottle = false}) =>
      taskMeta.refreshTaskOverview(bypassThrottle: bypassThrottle);

  List<Object?> get deleteTaskResults => taskMeta.deleteTaskResults;
  Map<String, String> get taskDisplayStatuses => taskMeta.taskDisplayStatuses;
  Map<String, Map<String, dynamic>> get taskLastErrors =>
      taskMeta.taskLastErrors;

  // ------------------------------------------------ workspace-context surface

  @override
  String? get chatWorkspaceId => workspaceContext.chatWorkspaceId;
  set chatWorkspaceId(String? value) => workspaceContext.chatWorkspaceId = value;

  @override
  String? get workspacePath => workspaceContext.workspacePath;
  set workspacePath(String? value) => workspaceContext.workspacePath = value;

  @override
  ChatDraftStore get chatDraftStore => workspaceContext.chatDraftStore;
  set chatDraftStore(ChatDraftStore value) =>
      workspaceContext.chatDraftStore = value;

  @override
  Future<WorkspacePrep> prepareWorkspace() =>
      workspaceContext.prepareWorkspace();

  @override
  Future<List<SkillEntry>> skills() => workspaceContext.skills();

  @override
  Future<List<Map<String, dynamic>>> modelProviderCatalog() =>
      workspaceContext.modelProviderCatalog();

  @override
  Future<Set<String>?> entitledProviderIds() =>
      workspaceContext.entitledProviderIds();

  @override
  Future<List<Map<String, dynamic>>> searchWorkspaceFiles(
    String query, {
    int limit = 50,
  }) =>
      workspaceContext.searchWorkspaceFiles(query, limit: limit);

  @override
  Future<bool> workspaceFilesReachable() =>
      workspaceContext.workspaceFilesReachable();

  @override
  Future<List<Map<String, dynamic>>> mentionSkills() =>
      workspaceContext.mentionSkills();

  @override
  Future<List<Map<String, dynamic>>> mentionSubagents() =>
      workspaceContext.mentionSubagents();

  @override
  List<({String id, String title})> mentionSessions() =>
      workspaceContext.mentionSessions();

  @override
  FileServicePort get fileService => workspaceContext.fileService;

  /// The default workspace file port (typed programming + legacy recorded
  /// method names). Tests that need scripted reads replace [fileService].
  RecordingFileServicePort get filePort =>
      workspaceContext.fileService as RecordingFileServicePort;

  List<Map<String, dynamic>> get modelProviderCatalogResult =>
      workspaceContext.modelProviderCatalogResult;
  set modelProviderCatalogResult(List<Map<String, dynamic>> value) =>
      workspaceContext.modelProviderCatalogResult = value;

  int get modelProviderCatalogCalls => workspaceContext.modelProviderCatalogCalls;

  Set<String>? get entitledProviderIdsResult =>
      workspaceContext.entitledProviderIdsResult;
  set entitledProviderIdsResult(Set<String>? value) =>
      workspaceContext.entitledProviderIdsResult = value;

  Object? get entitledProviderIdsError =>
      workspaceContext.entitledProviderIdsError;
  set entitledProviderIdsError(Object? value) =>
      workspaceContext.entitledProviderIdsError = value;

  int get entitledProviderIdsCalls => workspaceContext.entitledProviderIdsCalls;

  List<Map<String, dynamic>> get searchWorkspaceFilesResult =>
      workspaceContext.searchWorkspaceFilesResult;
  set searchWorkspaceFilesResult(List<Map<String, dynamic>> value) =>
      workspaceContext.searchWorkspaceFilesResult = value;

  Object? get searchWorkspaceFilesError =>
      workspaceContext.searchWorkspaceFilesError;
  set searchWorkspaceFilesError(Object? value) =>
      workspaceContext.searchWorkspaceFilesError = value;

  bool get workspaceFilesReachableResult =>
      workspaceContext.workspaceFilesReachableResult;
  set workspaceFilesReachableResult(bool value) =>
      workspaceContext.workspaceFilesReachableResult = value;

  List<Map<String, dynamic>> get mentionSubagentsResult =>
      workspaceContext.mentionSubagentsResult;
  set mentionSubagentsResult(List<Map<String, dynamic>> value) =>
      workspaceContext.mentionSubagentsResult = value;

  List<Map<String, dynamic>> get mentionSkillsResult =>
      workspaceContext.mentionSkillsResult;
  set mentionSkillsResult(List<Map<String, dynamic>> value) =>
      workspaceContext.mentionSkillsResult = value;

  List<({String id, String title})> get mentionSessionsResult =>
      workspaceContext.mentionSessionsResult;
  set mentionSessionsResult(List<({String id, String title})> value) =>
      workspaceContext.mentionSessionsResult = value;

  FileStat get fileStatResult => filePort.fileStatResult;
  set fileStatResult(FileStat value) => filePort.fileStatResult = value;

  MediaPreview get fileReadMediaResult => filePort.fileReadMediaResult;
  set fileReadMediaResult(MediaPreview value) =>
      filePort.fileReadMediaResult = value;

  TextChunk get fileReadTextResult => filePort.fileReadTextResult;
  set fileReadTextResult(TextChunk value) => filePort.fileReadTextResult = value;

  FileRange get fileReadRangeResult => filePort.fileReadRangeResult;
  set fileReadRangeResult(FileRange value) =>
      filePort.fileReadRangeResult = value;

  // ------------------------------------------------------- session-truth

  @override
  bool isSessionDeleted(String sessionId) =>
      truth.isSessionDeleted(sessionId);

  @override
  void forgetDeletedSession(String sessionId) =>
      truth.forgetDeletedSession(sessionId);

  @override
  bool isSessionMissing(String sessionId) =>
      truth.isSessionMissing(sessionId);

  @override
  void forgetMissingSession(String sessionId) =>
      truth.forgetMissingSession(sessionId);

  Set<String> get deletedSessionIds => truth.deletedSessionIds;
  List<String> get forgottenSessions => truth.forgottenSessions;
  Set<String> get missingSessionIds => truth.missingSessionIds;
  List<String> get forgottenMissingSessions => truth.forgottenMissingSessions;

  // --------------------------------------------------------------- git

  @override
  GitPort get git => gitAccess.git;

  List<(String, List<Object?>)> get gitCalls => gitAccess.gitCalls;

  Object? Function(String method, List<Object?> args)? get gitCallHandler =>
      gitAccess.gitCallHandler;
  set gitCallHandler(Object? Function(String method, List<Object?> args)? value) =>
      gitAccess.gitCallHandler = value;

  // ------------------------------------------------------------- quota

  @override
  Future<EntitlementView> entitlementSnapshot({bool force = false}) =>
      quota.entitlementSnapshot(force: force);

  @override
  QuotaResetController get quotaResetController => quota.quotaResetController;

  @override
  Future<Object?> quotaResetStatus({bool force = false}) =>
      quota.quotaResetStatus(force: force);

  @override
  Future<void> useQuotaReset(
    String resetType,
    String idempotencyKey, {
    String? preferredProviderId,
  }) =>
      quota.useQuotaReset(
        resetType,
        idempotencyKey,
        preferredProviderId: preferredProviderId,
      );

  @override
  Future<Object?> requestResetOpportunity(
    String idempotencyKey, {
    String? preferredProviderId,
  }) =>
      quota.requestResetOpportunity(
        idempotencyKey,
        preferredProviderId: preferredProviderId,
      );

  EntitlementView get entitlementResult => quota.entitlementResult;
  set entitlementResult(EntitlementView value) =>
      quota.entitlementResult = value;

  int get entitlementCalls => quota.entitlementCalls;

  Map<String, dynamic>? get quotaStatusResult => quota.quotaStatusResult;
  set quotaStatusResult(Map<String, dynamic>? value) =>
      quota.quotaStatusResult = value;

  int get quotaStatusCalls => quota.quotaStatusCalls;

  Object? get useQuotaError => quota.useQuotaError;
  set useQuotaError(Object? value) => quota.useQuotaError = value;

  List<(String, String?, String)> get useQuotaCalls => quota.useQuotaCalls;

  // ------------------------------------------- selection quote surface
  //
  // [QuoteCommentPort] stand-in (task 11-13-quote-comment-lite): the page
  // reads the gate synchronously on sheet open and seeds the probe once in
  // initState. Tests flip [selectionQuoteEntryEnabled] directly and program
  // [selectionQuoteSupportVerdict].

  /// Whether the long-press 「引用此段」 entry renders.
  @override
  bool selectionQuoteEntryEnabled = true;

  /// Programmed probe answer; null models unknown-method / transient failure.
  bool? selectionQuoteSupportVerdict;

  /// Number of probe calls (dedup/caching observability).
  int probeSelectionQuoteSupportCalls = 0;

  @override
  Future<bool?> probeSelectionQuoteSupport() async {
    probeSelectionQuoteSupportCalls++;
    return selectionQuoteSupportVerdict;
  }

  // ------------------------------------------------------------ side chat
  //
  // [SideChatPort] stand-in for the tab tests (design 11-11-btw-side-chat
  // §12). The production orchestration lives in DeviceSession (covered by
  // test/state/side_chat_host_test.dart); this fake only answers what a page
  // can observe: the registry view, the recorded orchestration calls and the
  // programmed create/close/destroy outcomes.

  /// Tabs per parent — the read view [sideChatTabs] answers.
  final Map<String, List<SideChatTab>> sideChatTabsByParent = {};

  /// Every `(parent, sessionId)` a close was issued for, in order.
  final List<(String, String)> closedSideChatTabs = [];

  /// Every `(parent, sessionId)` a destroy was issued for, in order.
  final List<(String, String)> destroyedSideChatTabs = [];

  /// Every `(parent, firstInput)` a create was issued for, in order.
  final List<(String, String?)> createdSideChatRequests = [];

  /// Every parent a restore was issued for, in order.
  final List<String> restoredSideChatParents = [];

  /// Programmed create outcomes, dequeued front-per-call: a [SideChatTab]
  /// answers it, a String becomes a fresh tab, an Exception/Error is thrown
  /// (empty → a `sess_side` tab), and a `Future<SideChatTab>` holds the
  /// answer open (the busy-window probe for the double-submit debounce).
  /// Mirrors the transport's
  /// [FakeConversation.createSelectionSideSessionResults] pattern.
  final List<Object?> createSideChatTabResults = [];

  /// Programmed destroy faults, dequeued front-per-call: null (default)
  /// succeeds. An Exception/Error models the delete failure that rethrows and
  /// leaves the tab in place (the retry path).
  final List<Object?> destroySideChatTabResults = [];

  @override
  List<SideChatTab> sideChatTabs(String parent) =>
      List.unmodifiable(sideChatTabsByParent[parent] ?? const <SideChatTab>[]);

  @override
  Future<void> restoreSideChatTabs(String parent) async {
    restoredSideChatParents.add(parent);
  }

  @override
  Future<void> closeSideChatTab(String parent, String sessionId) async {
    closedSideChatTabs.add((parent, sessionId));
    // Production contract: close never throws — any bridge answer degrades
    // to the completed local teardown (design §6). The channel-level fault
    // matrix lives in the state tests (DeviceSession + channelHandler).
    sideChatTabsByParent[parent]?.removeWhere((t) => t.sessionId == sessionId);
    notifyListeners();
  }

  @override
  Future<void> destroySideChatTab(String parent, String sessionId) async {
    destroyedSideChatTabs.add((parent, sessionId));
    // Production order: a non-idempotent delete fault rethrows with the tab
    // untouched (the user may retry); only a settled delete removes it.
    if (destroySideChatTabResults.isNotEmpty) {
      final next = destroySideChatTabResults.removeAt(0);
      if (next is Exception) throw next;
      if (next is Error) throw next;
    }
    sideChatTabsByParent[parent]?.removeWhere((t) => t.sessionId == sessionId);
    notifyListeners();
  }

  @override
  Future<SideChatTab> createSideChatTab(
    String parent, {
    String? firstInput,
  }) async {
    createdSideChatRequests.add((parent, firstInput));
    Object? answer;
    if (createSideChatTabResults.isNotEmpty) {
      answer = createSideChatTabResults.removeAt(0);
    }
    if (answer is Exception) throw answer;
    if (answer is Error) throw answer;
    // A pending future parks this call (and the page's busy window) until
    // the test completes it — the deterministic double-submit probe.
    if (answer is Future<SideChatTab>) answer = await answer;
    if (answer is Exception) throw answer;
    if (answer is Error) throw answer;
    final SideChatTab tab;
    if (answer is SideChatTab) {
      tab = answer;
    } else if (answer is String && answer.isNotEmpty) {
      tab = SideChatTab(sessionId: answer, ordinal: _nextSideChatOrdinal(parent));
    } else {
      tab = SideChatTab(
        sessionId: 'sess_side',
        ordinal: _nextSideChatOrdinal(parent),
      );
    }
    (sideChatTabsByParent[parent] ??= []).add(tab);
    notifyListeners();
    return tab;
  }

  int _nextSideChatOrdinal(String parent) {
    final used = {
      for (final tab in sideChatTabsByParent[parent] ?? const <SideChatTab>[])
        tab.ordinal,
    };
    var ordinal = 1;
    while (used.contains(ordinal)) {
      ordinal++;
    }
    return ordinal;
  }
}

/// Historical name kept for the page-test fixtures (`FakeChatGateway`),
/// now a thin alias over [ChatGatewayBundle].
class FakeChatGateway extends ChatGatewayBundle {}
