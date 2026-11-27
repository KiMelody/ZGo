import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zgo/protocol/mobile_task_view.dart';
import 'package:zgo/protocol/relay_transport.dart';

/// A bridge stub with the notifiers the link listens to. The tracker never
/// touches these; only [MobileTaskViewLink] does.
MobileTaskViewBridge bridgeOf({
  String sessionId = 'bridge-1',
  int? generation = 7,
  String workspaceKey = '/repo',
  String? workspacePath = '/repo',
  String? workspaceIdentity,
  ValueNotifier<int>? recovered,
  ValueNotifier<String?>? degraded,
  bool Function()? isDisposed,
}) =>
    MobileTaskViewBridge(
      sessionId: sessionId,
      generation: generation,
      workspaceKey: workspaceKey,
      workspacePath: workspacePath,
      workspaceIdentity: workspaceIdentity,
      recovered: recovered ?? ValueNotifier<int>(0),
      degraded: degraded ?? ValueNotifier<String?>(null),
      isDisposed: isDisposed ?? () => false,
    );

/// A tracker with an epoch, a bridge and a view recorded: the baseline most
/// flush assertions start from.
MobileTaskViewTracker readyTracker({
  String epoch = 'epoch-1',
  String? taskId = 'task-1',
}) {
  final tracker = MobileTaskViewTracker()
    ..request(epoch)
    ..setBridge(
      sessionId: 'bridge-1',
      generation: 7,
      workspaceKey: '/repo',
      workspacePath: '/repo',
    );
  if (taskId != null) tracker.setView(workspaceKey: '/repo', taskId: taskId);
  return tracker;
}

void main() {
  group('mobileTaskViewPayload', () {
    test('top level has exactly five keys without a generation', () {
      final payload = mobileTaskViewPayload(
        epoch: 'e',
        seq: 1,
        bridgeSessionId: 'b',
        view: null,
      );
      expect(payload.keys.toSet(), {
        'zcode_type',
        'epoch',
        'seq',
        'bridgeSessionId',
        'view',
      });
      expect(payload['zcode_type'], 'mobile-task-view-update');
      expect(payload['view'], isNull);
    });

    test('generation adds exactly one key when present', () {
      final payload = mobileTaskViewPayload(
        epoch: 'e',
        seq: 1,
        bridgeSessionId: 'b',
        bridgeGeneration: 3,
        view: const {'workspacePath': '/repo', 'taskId': 't'},
      );
      expect(payload.keys.toSet(), {
        'zcode_type',
        'epoch',
        'seq',
        'bridgeSessionId',
        'bridgeGeneration',
        'view',
      });
      expect(payload['bridgeGeneration'], 3);
    });

    test('generation 0 is still a real generation (no falsy drop)', () {
      final payload = mobileTaskViewPayload(
        epoch: 'e',
        seq: 1,
        bridgeSessionId: 'b',
        bridgeGeneration: 0,
        view: null,
      );
      expect(payload.containsKey('bridgeGeneration'), isTrue);
      expect(payload['bridgeGeneration'], 0);
    });
  });

  group('mobileTaskViewObject', () {
    test('no task id means a null view', () {
      expect(
        mobileTaskViewObject(workspacePath: '/repo', taskId: null),
        isNull,
      );
      expect(
        mobileTaskViewObject(workspacePath: '/repo', taskId: ''),
        isNull,
      );
    });

    test('identity is omitted when absent and carried when present', () {
      final bare = mobileTaskViewObject(workspacePath: '/repo', taskId: 't')!;
      expect(bare.keys.toSet(), {'workspacePath', 'taskId'});

      final withIdentity = mobileTaskViewObject(
        workspacePath: '/repo',
        workspaceIdentity: 'id-1',
        taskId: 't',
      )!;
      expect(withIdentity.keys.toSet(), {
        'workspacePath',
        'workspaceIdentity',
        'taskId',
      });
      expect(withIdentity['workspaceIdentity'], 'id-1');
    });
  });

  group('MobileTaskViewTracker', () {
    test('first frame has seq 1 and each frame increments', () {
      final tracker = readyTracker();
      expect(tracker.flush()!['seq'], 1);
      tracker.markDirty();
      expect(tracker.flush()!['seq'], 2);
      tracker.setView(workspaceKey: '/repo', taskId: 'task-2');
      expect(tracker.flush()!['seq'], 3);
    });

    test('a new epoch value resets the sequence; the same value does not', () {
      final tracker = readyTracker();
      expect(tracker.flush()!['seq'], 1);
      tracker.request('epoch-1');
      expect(tracker.flush()!['seq'], 2, reason: 'same epoch keeps counting');
      tracker.request('epoch-2');
      final frame = tracker.flush()!;
      expect(frame['seq'], 1,
          reason: 'a new epoch starts the sequence over');
      expect(frame['epoch'], 'epoch-2');
    });

    test('seed is ignored once an epoch is known', () {
      final tracker = MobileTaskViewTracker()..seed('epoch-1');
      expect(tracker.epoch, 'epoch-1');
      tracker.seed('epoch-2');
      expect(tracker.epoch, 'epoch-1');
      expect(tracker.flush(), isNull, reason: 'no bridge yet');
    });

    test('disconnected clears the epoch', () {
      final tracker = readyTracker();
      tracker.disconnected();
      expect(tracker.epoch, isNull);
      expect(tracker.flush(), isNull);
    });

    test('flush is null without a bridge, without an epoch, or clean', () {
      // No bridge, but an epoch and a dirty flag (request) are present.
      final noBridge = MobileTaskViewTracker()..request('e');
      expect(noBridge.flush(), isNull);

      final noEpoch = MobileTaskViewTracker()
        ..setBridge(
          sessionId: 'b',
          generation: 1,
          workspaceKey: '/repo',
          workspacePath: '/repo',
        );
      expect(noEpoch.flush(), isNull);

      final clean = readyTracker();
      expect(clean.flush(), isNotNull);
      expect(clean.flush(), isNull, reason: 'flush clears the dirty flag');
      expect(clean.isDirty, isFalse);
    });

    test('setBridge is a no-op when the id and generation are unchanged', () {
      final tracker = readyTracker();
      tracker.flush();
      tracker.setBridge(
        sessionId: 'bridge-1',
        generation: 7,
        workspaceKey: '/repo',
        workspacePath: '/repo',
      );
      expect(tracker.isDirty, isFalse);
      expect(tracker.flush(), isNull);
    });

    test('a new generation on the same workspace keeps the view', () {
      final tracker = readyTracker();
      tracker.flush();
      tracker.setBridge(
        sessionId: 'bridge-1',
        generation: 8,
        workspaceKey: '/repo',
        workspacePath: '/repo',
      );
      final frame = tracker.flush()!;
      expect(frame['bridgeGeneration'], 8);
      expect(frame['view'], {'workspacePath': '/repo', 'taskId': 'task-1'});
    });

    test('a bridge of another workspace clears the view', () {
      final tracker = readyTracker();
      tracker.flush();
      tracker.setBridge(
        sessionId: 'bridge-2',
        generation: 9,
        workspaceKey: '/other',
        workspacePath: '/other',
      );
      final frame = tracker.flush()!;
      expect(frame['bridgeSessionId'], 'bridge-2');
      expect(frame['view'], isNull,
          reason: 'the old view cannot be addressed through the new bridge');
    });

    test('a reopen of the same workspace keeps the view and its generation',
        () {
      final tracker = readyTracker();
      tracker.flush();
      // Reopen: same workspace, fresh session id and generation.
      tracker.setBridge(
        sessionId: 'bridge-reopen',
        generation: 8,
        workspaceKey: '/repo',
        workspacePath: '/repo',
      );
      final frame = tracker.flush()!;
      expect(frame['bridgeSessionId'], 'bridge-reopen');
      expect(frame['bridgeGeneration'], 8,
          reason: 'the reopen generation, not the old one');
      expect(frame['view'], {'workspacePath': '/repo', 'taskId': 'task-1'});
    });

    test('setView is dropped when the workspace is not the bridge\'s', () {
      final tracker = readyTracker();
      tracker.flush();
      tracker.setView(workspaceKey: '/other', taskId: 'task-x');
      expect(tracker.isDirty, isFalse);
      expect(tracker.flush(), isNull);
    });

    test('setView cannot record a view before a bridge is known', () {
      final tracker = MobileTaskViewTracker()..request('e');
      tracker.setView(workspaceKey: '/repo', taskId: 'task-1');
      expect(tracker.isDirty, isTrue, reason: 'request already dirtied it');
      tracker.setBridge(
        sessionId: 'b',
        generation: 1,
        workspaceKey: '/repo',
        workspacePath: '/repo',
      );
      // The view was never accepted, so the frame reports none.
      expect(tracker.flush()!['view'], isNull);
    });

    test('a null task id reports no view', () {
      final tracker = readyTracker(taskId: 'task-1');
      tracker.flush();
      tracker.setView(workspaceKey: '/repo', taskId: null);
      expect(tracker.flush()!['view'], isNull);
    });

    test('the view copies the bridge path and identity verbatim', () {
      final tracker = MobileTaskViewTracker()
        ..request('e')
        ..setBridge(
          sessionId: 'b',
          generation: 3,
          workspaceKey: 'scope-id',
          workspacePath: '/repo/canonical',
          workspaceIdentity: 'scope-id',
        )
        ..setView(workspaceKey: 'scope-id', taskId: 'task-1');
      final view = tracker.flush()!['view'] as Map<String, dynamic>;
      expect(view['workspacePath'], '/repo/canonical');
      expect(view['workspaceIdentity'], 'scope-id');
      expect(view['taskId'], 'task-1');
    });

    test('generation-less bridge omits the generation key', () {
      final tracker = MobileTaskViewTracker()
        ..request('e')
        ..setBridge(
          sessionId: 'b',
          generation: null,
          workspaceKey: '/repo',
          workspacePath: '/repo',
        );
      final frame = tracker.flush()!;
      expect(frame.containsKey('bridgeGeneration'), isFalse);
    });
  });

  group('MobileTaskViewLink', () {
    late _FakeRelay relay;
    late MobileTaskViewLink link;

    setUp(() {
      relay = _FakeRelay();
      link = MobileTaskViewLink(relay);
    });

    tearDown(() => link.dispose());

    /// The wiring's request path: record the epoch, then flush. Mirrors
    /// `_dispatchPayload`'s `mobile-task-view-request` branch.
    void request(String epoch) {
      link.request(epoch);
      link.flush();
    }

    test('a request with no bridge sends nothing', () {
      request('epoch-1');
      expect(relay.sent, isEmpty);
    });

    test('a request after a bridge is adopted resends the view once', () {
      link.adoptBridge(bridgeOf());
      link.setView(workspaceKey: '/repo', taskId: 'task-1');
      request('epoch-1');

      expect(relay.sent, hasLength(1));
      final frame = relay.sent.single;
      expect(frame['zcode_type'], 'mobile-task-view-update');
      expect(frame['epoch'], 'epoch-1');
      expect(frame['seq'], 1);
      expect(frame['bridgeSessionId'], 'bridge-1');
      expect(frame['bridgeGeneration'], 7);
      expect(frame['view'], {'workspacePath': '/repo', 'taskId': 'task-1'},
          reason: 'a resend must carry the view the desktop asked for');
    });

    test('no frame goes out while the relay is not paired', () {
      relay.stateNotifier.value = RelayState.reconnecting;
      link.adoptBridge(bridgeOf());
      link.setView(workspaceKey: '/repo', taskId: 'task-1');
      request('epoch-1');

      expect(relay.sent, isEmpty, reason: 'the gate blocks, the flag stays');

      relay.stateNotifier.value = RelayState.paired;
      link.paired();
      expect(relay.sent, hasLength(1));
    });

    test('no frame goes out while the bridge is degraded', () {
      final degraded = ValueNotifier<String?>('rpc-fault');
      link.adoptBridge(bridgeOf(degraded: degraded));
      link.setView(workspaceKey: '/repo', taskId: 'task-1');
      request('epoch-1');
      expect(relay.sent, isEmpty, reason: 'the gate blocks, the flag stays');

      degraded.value = null;
      link.paired();
      expect(relay.sent, hasLength(1));
    });

    test('no frame goes out once the bridge is disposed', () {
      var disposed = false;
      link.adoptBridge(bridgeOf(isDisposed: () => disposed));
      link.setView(workspaceKey: '/repo', taskId: 'task-1');
      request('epoch-1');
      expect(relay.sent, hasLength(1));

      disposed = true;
      link.setView(workspaceKey: '/repo', taskId: 'task-2');
      link.paired();
      expect(relay.sent, hasLength(1));
    });

    test('recovery resends exactly one frame for the current view', () {
      final recovered = ValueNotifier<int>(0);
      link.adoptBridge(bridgeOf(recovered: recovered));
      link.setView(workspaceKey: '/repo', taskId: 'task-1');
      request('epoch-1');
      expect(relay.sent, hasLength(1));

      recovered.value += 1;
      expect(relay.sent, hasLength(2),
          reason: 'recovery resends the view the desktop dropped');
      expect(relay.sent.last['seq'], 2);
      expect(relay.sent.last['view'],
          {'workspacePath': '/repo', 'taskId': 'task-1'});
    });

    test('a second recovery resends again (one listener, no stacking)', () {
      final recovered = ValueNotifier<int>(0);
      link.adoptBridge(bridgeOf(recovered: recovered));
      request('epoch-1');
      expect(relay.sent, hasLength(1), reason: 'the request frame');

      recovered.value += 1;
      recovered.value += 1;
      expect(relay.sent, hasLength(3),
          reason: 'two recoveries, one frame each - never two per one');
    });

    test('replacing the bridge removes the old listener', () {
      final recoveredA = ValueNotifier<int>(0);
      final recoveredB = ValueNotifier<int>(0);
      link.adoptBridge(bridgeOf(
        sessionId: 'bridge-a',
        generation: 1,
        workspaceKey: '/a',
        workspacePath: '/a',
        recovered: recoveredA,
      ));
      request('epoch-1');
      expect(relay.sent, hasLength(1));
      final afterFirst = relay.sent.length;

      link.selectBridge(bridgeOf(
        sessionId: 'bridge-b',
        generation: 2,
        workspaceKey: '/b',
        workspacePath: '/b',
        recovered: recoveredB,
      ));
      request('epoch-1');
      expect(relay.sent, hasLength(afterFirst + 1));

      final afterSwap = relay.sent.length;
      recoveredA.value += 1;
      expect(relay.sent, hasLength(afterSwap),
          reason: 'the old bridge no longer drives anything');

      recoveredB.value += 1;
      expect(relay.sent, hasLength(afterSwap + 1));
    });

    test('a stale listener firing after a swap sends nothing', () {
      final recoveredA = _TrackedNotifier();
      link.adoptBridge(bridgeOf(recovered: recoveredA));
      // Establish an epoch first: without one, flush returns null for that
      // reason alone and the test could not distinguish a stale listener.
      request('epoch-1');
      expect(relay.sent, hasLength(1),
          reason: 'the epoch makes a send possible');

      link.selectBridge(bridgeOf(
        sessionId: 'bridge-b',
        generation: 2,
        workspaceKey: '/b',
        workspacePath: '/b',
      ));
      recoveredA.value += 1;
      expect(recoveredA.isObserved, isFalse,
          reason: 'the swap must detach the old listener, not rely on the '
              'identity check to make it inert');
      expect(relay.sent, hasLength(1),
          reason: 'the old bridge must be detached, not just ignored');
    });

    test('adoptBridge ignores a bridge of another workspace', () {
      link.adoptBridge(bridgeOf(
        sessionId: 'bridge-a',
        generation: 1,
        workspaceKey: '/a',
        workspacePath: '/a',
      ));
      link.adoptBridge(bridgeOf(
        sessionId: 'bridge-b',
        generation: 2,
        workspaceKey: '/b',
        workspacePath: '/b',
      ));
      link.setView(workspaceKey: '/a', taskId: 'task-1');
      request('epoch-1');
      expect(relay.sent.single['bridgeSessionId'], 'bridge-a',
          reason: 'the tracker stays on its own workspace bridge');
    });

    test('adoptBridge ignores a ready reply without a workspace path', () {
      link.adoptBridge(bridgeOf(workspacePath: null));
      request('epoch-1');
      expect(relay.sent, isEmpty);
    });

    test('a bridge reopen on the same session keeps one listener', () {
      final recovered = ValueNotifier<int>(0);
      link.adoptBridge(bridgeOf(recovered: recovered));
      request('epoch-1');
      expect(relay.sent, hasLength(1));

      // Reopen: same session notifiers, new session id and generation.
      link.adoptBridge(bridgeOf(
        sessionId: 'bridge-1-reopened',
        generation: 8,
        recovered: recovered,
      ));
      recovered.value += 1;

      expect(relay.sent, hasLength(2),
          reason: 'a reopen must not stack a second recovery listener');
      expect(relay.sent.last['bridgeSessionId'], 'bridge-1-reopened');
    });

    test('replacing the bridge leaves no listener on the old bridge', () {
      final recoveredA = _TrackedNotifier();
      final recoveredB = _TrackedNotifier();
      link.adoptBridge(bridgeOf(
        sessionId: 'bridge-a',
        generation: 1,
        workspaceKey: '/a',
        workspacePath: '/a',
        recovered: recoveredA,
      ));
      expect(recoveredA.isObserved, isTrue,
          reason: 'the adopted bridge drives the resends');

      link.selectBridge(bridgeOf(
        sessionId: 'bridge-b',
        generation: 2,
        workspaceKey: '/b',
        workspacePath: '/b',
        recovered: recoveredB,
      ));
      expect(recoveredA.isObserved, isFalse,
          reason: 'the old listener must be detached, not just ignored');
      expect(recoveredB.isObserved, isTrue);
    });

    test('dispose detaches the recovery listener', () {
      final recovered = _TrackedNotifier();
      link.adoptBridge(bridgeOf(recovered: recovered));
      expect(recovered.isObserved, isTrue);

      link.dispose();
      expect(recovered.isObserved, isFalse,
          reason: 'a disposed link must not stay attached');
    });

    test('seedFromBootstrap only takes the first epoch', () {
      link.seedFromBootstrap({'mobileTaskViewEpoch': 'handshake-1'});
      expect(link.tracker.epoch, 'handshake-1',
          reason: 'the handshake seeds before any request frame');
      link.seedFromBootstrap({'mobileTaskViewEpoch': 'handshake-2'});
      expect(link.tracker.epoch, 'handshake-1',
          reason: 'a later seed must not replace the first one');
      link.request('request-1');
      expect(link.tracker.epoch, 'request-1');
    });

    test('seedFromBootstrap ignores a non-string or empty epoch', () {
      link.seedFromBootstrap({'mobileTaskViewEpoch': 7});
      link.seedFromBootstrap({'mobileTaskViewEpoch': ''});
      expect(link.tracker.epoch, isNull);
    });
  });
}

class _FakeRelay implements RelayTransport {
  final stateNotifier = ValueNotifier<RelayState>(RelayState.paired);
  final sent = <Map<String, dynamic>>[];

  @override
  Stream<Map<String, dynamic>> get payloads => const Stream.empty();

  @override
  ValueListenable<RelayState> get stateListenable => stateNotifier;

  @override
  RelayState get state => stateNotifier.value;

  @override
  Stream<RelayFailure> get failures => const Stream.empty();

  @override
  Future<void> start() async {}

  @override
  void sendPayload(Map<String, dynamic> payload) => sent.add(payload);

  @override
  void sendMobileDiagnostic(String event, [Map<String, dynamic>? fields]) {}

  @override
  Future<void> dispose() async {}
}

/// A notifier that reports whether anything is listening. `hasListeners` is
/// protected on [ChangeNotifier]; this subclass exposes it to the tests.
class _TrackedNotifier extends ValueNotifier<int> {
  _TrackedNotifier() : super(0);

  bool get isObserved => hasListeners;
}
