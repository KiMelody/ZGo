import 'package:flutter/foundation.dart';

import 'relay_transport.dart';

// R5 task-view frame (`mobile-task-view-update`).
//
// The desktop's zod object for the update frame is strict: one extra key fails
// the whole frame. The desktop silently drops an update unless every guard in
// `applyMobileTaskViewUpdate` passes:
//
//   transport paired · epoch equals the desktop epoch · seq greater than the
//   last accepted one · the desktop's current bridge announced ready and not
//   degraded · bridgeSessionId and bridgeGeneration strictly equal the
//   bridge's (generation present iff the bridge has one) · the view's
//   workspacePath and identity-derived workspace key equal the bridge's.
//
// This layer builds the frame and keeps sender-side state; the link's flush
// gate decides whether the relay may send right now.

/// Builds the `mobile-task-view-update` payload.
///
/// [bridgeGeneration] is omitted entirely when null: the desktop compares it
/// strictly, so an explicit null would fail against a generation-less bridge.
/// `view` is always present, null meaning "no task in view" (the schema
/// requires the key).
Map<String, dynamic> mobileTaskViewPayload({
  required String epoch,
  required int seq,
  required String bridgeSessionId,
  int? bridgeGeneration,
  required Map<String, dynamic>? view,
}) {
  final payload = <String, dynamic>{
    'zcode_type': 'mobile-task-view-update',
    'epoch': epoch,
    'seq': seq,
    'bridgeSessionId': bridgeSessionId,
    'view': view,
  };
  if (bridgeGeneration != null) payload['bridgeGeneration'] = bridgeGeneration;
  return payload;
}

/// The view object `{workspacePath, workspaceIdentity?, taskId}`, or null when
/// there is no task in view (the desktop schema accepts a null view).
Map<String, dynamic>? mobileTaskViewObject({
  required String workspacePath,
  String? workspaceIdentity,
  String? taskId,
}) {
  if (taskId == null || taskId.isEmpty) return null;
  final view = <String, dynamic>{
    'workspacePath': workspacePath,
    'taskId': taskId,
  };
  if (workspaceIdentity != null) view['workspaceIdentity'] = workspaceIdentity;
  return view;
}

/// Sender-side state machine, mirroring the web client's `fCr`.
///
/// The sequence starts at 1 and resets only when the epoch value changes. A
/// frame is produced only when a bridge, an epoch and a dirty flag are all
/// present; producing one clears the dirty flag and advances the sequence.
///
/// Deliberate differences from the official client:
///
/// - A bridge change clears the view only when the new bridge belongs to a
///   different workspace. The official client always clears and relies on the
///   page re-reporting; ZGo pages do not re-report after a bridge reopen.
/// - There is no `suspend()`: ZGo relays have no suspended state, and the
///   state layer reports an empty view when leaving a task.
/// - The "current bridge" is the bridge of the viewed workspace, picked by the
///   caller, because ZGo can hold several workspace bridges at once.
class MobileTaskViewTracker {
  _TrackedBridge? _bridge;
  String? _epoch;
  int _seq = 0;
  bool _dirty = false;

  /// The task being reported; empty means "no task in view".
  String? _taskId;

  /// The workspace key [_taskId] belongs to: the tracked bridge's key when the
  /// view was recorded.
  String? _viewWorkspaceKey;

  String? get epoch => _epoch;
  int get seq => _seq;
  bool get isDirty => _dirty;

  /// The tracked bridge's workspace key, null before any bridge is recorded.
  String? get workspaceKey => _bridge?.workspaceKey;

  /// Seeds the epoch from the handshake result. Only takes effect while no
  /// epoch is known: the desktop's request frame is authoritative.
  void seed(String epoch) {
    if (_epoch != null) return;
    request(epoch);
  }

  /// Records the epoch from the desktop's request frame. A changed value
  /// resets the sequence, so the first frame of the new epoch is 1.
  void request(String epoch) {
    if (_epoch != epoch) _seq = 0;
    _epoch = epoch;
    _dirty = true;
  }

  /// The link dropped: the desktop's epoch died with it.
  void disconnected() {
    _epoch = null;
    _dirty = true;
  }

  /// Marks the current view for a resend without changing it.
  void markDirty() {
    _dirty = true;
  }

  /// Records the bridge the view is addressed through. A no-op while the
  /// session id and generation are both unchanged. A bridge of another
  /// workspace clears the view; a reopen of the same workspace keeps it.
  void setBridge({
    required String sessionId,
    int? generation,
    required String? workspaceKey,
    String? workspacePath,
    String? workspaceIdentity,
  }) {
    final current = _bridge;
    if (current != null &&
        current.sessionId == sessionId &&
        current.generation == generation) {
      return;
    }
    if (_taskId != null && _viewWorkspaceKey != workspaceKey) _taskId = null;
    _bridge = _TrackedBridge(
      sessionId: sessionId,
      generation: generation,
      workspaceKey: workspaceKey,
      workspacePath: workspacePath,
      workspaceIdentity: workspaceIdentity,
    );
    _dirty = true;
  }

  /// Records the task being viewed. Ignored unless [workspaceKey] is the
  /// tracked bridge's workspace: the desktop would drop such a view anyway.
  void setView({required String? workspaceKey, String? taskId}) {
    if (_bridge == null) return;
    if (workspaceKey != _bridge!.workspaceKey) return;
    _taskId = taskId;
    _viewWorkspaceKey = workspaceKey;
    _dirty = true;
  }

  /// Produces the next frame, or null when there is nothing to send (no
  /// bridge, no epoch, or nothing dirty). The sequence advances only when a
  /// frame is produced, so a caller that could not send keeps its dirty flag
  /// and burns no sequence number.
  Map<String, dynamic>? flush() {
    final bridge = _bridge;
    final epoch = _epoch;
    if (bridge == null || epoch == null || !_dirty) return null;
    final path = bridge.workspacePath;
    final view = path == null
        ? null
        : mobileTaskViewObject(
            workspacePath: path,
            workspaceIdentity: bridge.workspaceIdentity,
            taskId: _taskId,
          );
    _dirty = false;
    return mobileTaskViewPayload(
      epoch: epoch,
      seq: ++_seq,
      bridgeSessionId: bridge.sessionId,
      bridgeGeneration: bridge.generation,
      view: view,
    );
  }
}

class _TrackedBridge {
  final String sessionId;
  final int? generation;
  final String? workspaceKey;
  final String? workspacePath;
  final String? workspaceIdentity;
  const _TrackedBridge({
    required this.sessionId,
    required this.generation,
    required this.workspaceKey,
    required this.workspacePath,
    required this.workspaceIdentity,
  });
}

/// One bridge as the link needs it, captured from the ready reply plus the
/// health signals of the session that owns it.
///
/// The workspace values are the ready reply's own: the desktop compares the
/// view against its current bridge strictly, so nothing is re-derived here.
class MobileTaskViewBridge {
  final String sessionId;
  final int? generation;
  final String? workspaceKey;
  final String? workspacePath;
  final String? workspaceIdentity;

  /// The owning session's recovery counter. Its identity doubles as the bridge
  /// identity: a reopen swaps the transport under the same notifier.
  final ValueListenable<int> recovered;

  /// Non-null while the bridge is degraded.
  final ValueListenable<String?> degraded;

  final bool Function() isDisposed;

  const MobileTaskViewBridge({
    required this.sessionId,
    required this.generation,
    required this.workspaceKey,
    required this.workspacePath,
    required this.workspaceIdentity,
    required this.recovered,
    required this.degraded,
    required this.isDisposed,
  });
}

/// Binds the tracker to a relay: owns the may-send gate and the frame emission.
///
/// Before every flush the gate checks three things: the relay is paired, the
/// tracked bridge is not disposed, and it is not degraded. A failing gate keeps
/// the dirty flag, so the view goes out once the gate passes again.
///
/// At most one `recovered` listener is attached at a time. It belongs to the
/// tracked bridge's session and is replaced (old one removed first) when the
/// tracker is pointed at another bridge. A reopen of the same session swaps the
/// transport under the same notifiers, so the listener survives it.
class MobileTaskViewLink {
  final RelayTransport _relay;
  final MobileTaskViewTracker tracker = MobileTaskViewTracker();

  MobileTaskViewBridge? _bridge;
  VoidCallback? _recoveredListener;

  MobileTaskViewLink(this._relay);

  /// Seeds the epoch from the bootstrap handshake result, when the desktop
  /// provided one. Old desktops send no epoch and never request the view, so
  /// the tracker then never emits a frame.
  void seedFromBootstrap(Map<String, dynamic> result) {
    final epoch = result['mobileTaskViewEpoch'];
    if (epoch is String && epoch.isNotEmpty) tracker.seed(epoch);
  }

  /// Records the epoch the desktop asked for. The caller flushes afterwards:
  /// whether the relay may send right now is the caller's gate, not this
  /// object's.
  void request(String epoch) => tracker.request(epoch);

  /// The relay left the paired state: the desktop's epoch is gone with it.
  void disconnected() => tracker.disconnected();

  /// The relay became `paired` again (or for the first time).
  void paired() => flush();

  /// Emits one frame when the gate passes. On a failing gate the dirty flag
  /// stays, so the next allowed flush carries the pending view.
  void flush() {
    if (_relay.state != RelayState.paired) return;
    final bridge = _bridge;
    if (bridge == null || bridge.isDisposed()) return;
    if (bridge.degraded.value != null) return;
    final payload = tracker.flush();
    if (payload == null) return;
    _relay.sendPayload(payload);
  }

  /// Adopts a bridge that just attached its stack, but only while it serves the
  /// workspace already tracked (or none is tracked yet). A bridge of another
  /// workspace is ignored: the tracker stays on the viewed workspace's bridge.
  /// A ready reply without a workspace path cannot address any view and is
  /// ignored as well.
  void adoptBridge(MobileTaskViewBridge bridge) {
    final path = bridge.workspacePath;
    if (path == null || path.isEmpty) return;
    final tracked = tracker.workspaceKey;
    if (tracked != null && tracked != bridge.workspaceKey) return;
    _pointAt(bridge);
  }

  /// Points the tracker at the bridge of the viewed workspace. Unlike
  /// [adoptBridge] this always applies: it is the bridge the state layer just
  /// reported a view for, so a switch to another workspace is followed.
  void selectBridge(MobileTaskViewBridge bridge) => _pointAt(bridge);

  /// Records the task being viewed; the caller flushes afterwards.
  void setView({required String? workspaceKey, String? taskId}) =>
      tracker.setView(workspaceKey: workspaceKey, taskId: taskId);

  void _pointAt(MobileTaskViewBridge bridge) {
    tracker.setBridge(
      sessionId: bridge.sessionId,
      generation: bridge.generation,
      workspaceKey: bridge.workspaceKey,
      workspacePath: bridge.workspacePath,
      workspaceIdentity: bridge.workspaceIdentity,
    );
    _watchRecovery(bridge);
  }

  /// Attaches at most one `recovered` listener per bridge. The callback first
  /// confirms the tracked bridge still owns that notifier, then marks the view
  /// dirty and resends it: the desktop drops frames while the bridge is
  /// degraded, so the view must go out again once recovery clears.
  void _watchRecovery(MobileTaskViewBridge bridge) {
    final previous = _bridge;
    final listener = _recoveredListener;
    if (previous != null &&
        listener != null &&
        identical(previous.recovered, bridge.recovered)) {
      // Same session, new stack (a reopen): keep the single listener.
      _bridge = bridge;
      return;
    }
    if (previous != null && listener != null) {
      previous.recovered.removeListener(listener);
    }
    if (bridge.isDisposed()) return;
    void onRecovered() {
      final current = _bridge;
      if (current == null) return;
      if (!identical(current.recovered, bridge.recovered)) return;
      if (current.isDisposed()) return;
      tracker.markDirty();
      flush();
    }

    _bridge = bridge;
    _recoveredListener = onRecovered;
    bridge.recovered.addListener(onRecovered);
  }

  /// Detaches the recovery listener; the owning client calls this once, from
  /// its own dispose.
  void dispose() {
    final listener = _recoveredListener;
    final bridge = _bridge;
    if (bridge != null && listener != null) {
      bridge.recovered.removeListener(listener);
    }
    _bridge = null;
    _recoveredListener = null;
  }
}
