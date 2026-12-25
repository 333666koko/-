// SPDX-License-Identifier: GPL-3.0-only
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/sync_models.dart';
import 'package:luna/perlica/sync_protocol.dart';
import 'package:luna/perlica/sync_session.dart';

const _scope = PerlicaSettlementScope(
  session: 'synthetic-session', revision: 'synthetic-revision', tab: 'synthetic-tab',
);
const _deployment = 'dddddddddddddddddddddddddddddddd';
const _peer = PerlicaPeerRef(
  address: 'loopback://synthetic-host',
  identityRef: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', generation: 2,
);
const _other = PerlicaPeerRef(
  address: 'loopback://synthetic-other',
  identityRef: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', generation: 1,
);
const _turn = PerlicaConfirmedTurn(
  id: '11111111111111111111111111111111',
  user: 'A synthetic question', observedTimelineVersion: 2,
);

PerlicaPeerRef _generation(int generation) => PerlicaPeerRef(
  address: _peer.address, identityRef: _peer.identityRef,
  deviceId: _peer.deviceId, generation: generation,
);

class _Gate {
  final entered = Completer<void>();
  final release = Completer<void>();

  Future<void> wait() {
    entered.complete();
    return release.future;
  }
}

class _Store extends MemoryPerlicaSettlementQueueStore {
  _Store() : super(scope: _scope, deploymentRef: _deployment);

  var loads = 0;
  final saves = <PerlicaSyncPrivateState>[];
  _Gate? loadGate;
  _Gate? saveGate;
  bool failLoad = false;
  bool failSave = false;
  int? floor;

  Future<void> seed({List<PerlicaConfirmedTurn> queue = const [_turn]}) =>
      super.saveState(PerlicaSyncPrivateState(_peer, queue));
  Future<PerlicaSyncPrivateState> inspect() => super.loadState();

  @override
  Future<PerlicaSyncPrivateState> loadState() async {
    loads++;
    final result = await super.loadState();
    await loadGate?.wait();
    if (failLoad) throw StateError('synthetic load failure');
    return result;
  }

  @override
  Future<void> saveState(PerlicaSyncPrivateState state) async {
    saves.add(state);
    final gate = saveGate;
    saveGate = null;
    await gate?.wait();
    if (failSave) throw StateError('synthetic save failure');
    await super.saveState(state);
  }

  @override
  int? settlementRefreshFloor(PerlicaPeerRef peer) =>
      peer.sameBinding(_peer) && peer.generation == _peer.generation
          ? floor ?? super.settlementRefreshFloor(peer)
          : super.settlementRefreshFloor(peer);
}

class _Host implements PerlicaSyncProtocol {
  final requests = <PerlicaSyncRequest>[];
  var version = 3;
  var exactResult = PerlicaSyncReplyStatus.notFound;

  @override
  Future<PerlicaSyncReply> exchange(PerlicaSyncRequest request) async {
    requests.add(request);
    expect(request.operation, PerlicaSyncOperation.read);
    expect(request.turn, isNull, reason: 'cold pending turns are never resent');
    final peer = request.peerRef;
    final status = request.turnId == null
        ? PerlicaSyncReplyStatus.applied : exactResult;
    final turn = request.turnId != null && status == PerlicaSyncReplyStatus.applied
        ? PerlicaSavedTurn(
            id: _turn.id, seq: 1, user: _turn.user,
            assistant: 'Synthetic host response', at: 30,
          ) : null;
    return PerlicaSyncReply(
      requestId: request.requestId, generation: peer.generation, status: status,
      lease: PerlicaSyncLease(
        deviceId: peer.deviceId, identityRef: peer.identityRef, address: peer.address,
        generation: peer.generation, issuedAt: 10, expiresAt: 100,
        phase: 'active', capability: PerlicaSyncCapability.chatOnly,
      ),
      timeline: PerlicaTimeline(
        enabled: status == PerlicaSyncReplyStatus.applied, version: version,
        turns: turn == null ? const [] : [turn], hasMore: false,
      ),
      turn: turn,
    );
  }
}

class _Fixture {
  final host = _Host();
  final store = _Store();
  final token = Object();
  var now = 20;
  var serial = 0;

  PerlicaSyncSession session() => PerlicaSyncSession(
    protocol: host, privateStore: store, clock: () => now,
    requestIdFactory: () => (++serial).toRadixString(16).padLeft(32, '0'),
    settlement: PerlicaSyncSettlement(
      scope: _scope, deploymentRef: _deployment, activeScope: (_, _, _) => token,
      issueRequest: () async => fail('no explicit review expected'),
      signRequest: (_) async => fail('no signing expected'),
      resolve: (_, _) async => fail('no resolution expected'),
      verifyReceipt: (_, _) async => fail('no verification expected'),
    ),
  );
}

void main() {
  for (final bindFirst in [true, false]) {
    test('same cold generation keeps pending and provenance, bind first=$bindFirst', () async {
      final fixture = _Fixture();
      final store = fixture.store;
      await store.seed();
      final session = fixture.session();
      if (bindFirst) {
        await session.rememberPeerReference(_generation(2));
        await session.restorePeerReference();
      } else {
        await session.restorePeerReference();
        await session.rememberPeerReference(_generation(2));
      }
      expect(store.loads, 1);
      expect(store.saves.single.queue, [_turn]);
      expect(session.hasUnresolvedTurns, isTrue);
      expect(session.snapshot.status, PerlicaSyncStatus.offline);
      expect(session.snapshot.timeline.enabled, isFalse);
      expect(session.canReviewUnresolved, isFalse);
      expect(await session.flush(_turn.id), PerlicaSyncReplyStatus.unknown);
      expect(fixture.host.requests, isEmpty);
      await session.refresh();
      expect(fixture.host.requests.map((r) => r.turnId), [null, _turn.id]);
      expect(fixture.host.requests.first.observedTimelineVersion, 2);
      expect(session.canReviewUnresolved, isTrue);
      expect(await session.queueConfirmedMessage(
        _turn, explicitUserConfirmation: true,
      ), PerlicaSyncReplyStatus.unknown);
    });
  }

  test('concurrent restores share one load and publish exactly once', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    final gate = store.loadGate = _Gate();
    final session = fixture.session();
    final first = session.restorePeerReference();
    final second = session.restorePeerReference();
    await gate.entered.future;
    expect(store.loads, 1);
    expect(session.snapshot.status, PerlicaSyncStatus.unpaired);
    expect(session.hasUnresolvedTurns, isFalse);
    gate.release.complete();
    await Future.wait([first, second]);
    expect(session.bindingRevision, 1);
    expect(session.hasUnresolvedTurns, isTrue);
    expect(store.saves, isEmpty);
  });

  for (final bindFirst in [true, false]) {
    test('overlapped cold restore/bind waits for write, bind first=$bindFirst', () async {
      final fixture = _Fixture();
      final store = fixture.store;
      await store.seed();
      final load = store.loadGate = _Gate();
      final save = store.saveGate = _Gate();
      final session = fixture.session();
      final first = bindFirst ? session.rememberPeerReference(_peer)
          : session.restorePeerReference();
      await load.entered.future;
      final second = bindFirst ? session.restorePeerReference()
          : session.rememberPeerReference(_peer);
      expect(store.saves, isEmpty);
      load.release.complete();
      await save.entered.future;
      expect(store.loads, 1);
      expect(session.hasUnresolvedTurns, isFalse);
      await expectLater(session.refresh(), throwsStateError);
      expect((await store.inspect()).queue, [_turn]);
      save.release.complete();
      await Future.wait([first, second]);
      expect(session.hasUnresolvedTurns, isTrue);
      expect(store.saves.single.queue, [_turn]);
    });
  }

  test('cold authority switch never saves or sends the previous pending turn', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    final load = store.loadGate = _Gate();
    final session = fixture.session();
    final restore = session.restorePeerReference();
    await load.entered.future;
    final replace = session.rememberPeerReference(_other);
    expect(store.saves, isEmpty);
    expect(session.hasUnresolvedTurns, isFalse);
    expect((await store.inspect()).queue, [_turn]);
    load.release.complete();
    await Future.wait([restore, replace]);
    expect(store.saves.single.peer, _other);
    expect(store.saves.single.queue, isEmpty);
    expect(session.hasUnresolvedTurns, isFalse);
    await session.refresh();
    final request = fixture.host.requests.single;
    expect(request.peerRef, _other);
    expect(request.turnId, isNull);
    expect(request.observedTimelineVersion, 0);
  });

  test('failed shared load never writes and explicit retry preserves pending', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    final gate = store.loadGate = _Gate();
    store.failLoad = true;
    final session = fixture.session();
    final read = expectLater(session.restorePeerReference(), throwsStateError);
    final bind = expectLater(session.rememberPeerReference(_other), throwsStateError);
    await gate.entered.future;
    expect(store.saves, isEmpty);
    gate.release.complete();
    await Future.wait([read, bind]);
    expect(store.loads, 1);
    expect(store.saves, isEmpty);
    expect((await store.inspect()).queue, [_turn]);
    expect(session.hasUnresolvedTurns, isFalse);
    await expectLater(session.refresh(), throwsStateError);
    store.loadGate = null;
    store.failLoad = false;
    await session.rememberPeerReference(_peer);
    expect(store.loads, 2);
    expect(session.hasUnresolvedTurns, isTrue);
    expect(store.saves.single.queue, [_turn]);
  });

  test('failed restore alone leaves initialization retryable', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    store.failLoad = true;
    final session = fixture.session();
    await expectLater(session.restorePeerReference(), throwsStateError);
    expect(session.snapshot.status, PerlicaSyncStatus.unpaired);
    expect(session.hasUnresolvedTurns, isFalse);
    store.failLoad = false;
    await session.restorePeerReference();
    expect(store.loads, 2);
    expect(store.saves, isEmpty);
    expect(session.hasUnresolvedTurns, isTrue);
  });

  test('superseded cold bind never writes a different binding before the winner', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    final gate = store.loadGate = _Gate();
    final session = fixture.session();
    final obsolete = expectLater(session.rememberPeerReference(_other), throwsStateError);
    await gate.entered.future;
    final winner = session.rememberPeerReference(_peer);
    gate.release.complete();
    await Future.wait([obsolete, winner]);
    expect(store.loads, 1);
    expect(store.saves.single.peer, _peer);
    expect(store.saves.single.queue, [_turn]);
    expect(session.hasUnresolvedTurns, isTrue);
  });

  test('failed replacement write neither activates it nor rebinds the old peer', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    store.failSave = true;
    final session = fixture.session();
    await expectLater(session.rememberPeerReference(_other), throwsStateError);
    await session.restorePeerReference();
    expect(session.hasUnresolvedTurns, isFalse);
    await expectLater(session.refresh(), throwsStateError);
    expect((await store.inspect()).peer, _peer);
    expect((await store.inspect()).queue, [_turn]);
    store.failSave = false;
    await session.rememberPeerReference(_peer);
    expect(store.saves.last.queue, [_turn]);
    expect(session.hasUnresolvedTurns, isTrue);
  });

  test('revoke during load fences old and staged peers and only writes the erase', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    final gate = store.loadGate = _Gate();
    final session = fixture.session();
    final read = session.restorePeerReference();
    final bind = expectLater(session.rememberPeerReference(_other), throwsStateError);
    await gate.entered.future;
    final revoke = session.revoke();
    expect(session.snapshot.status, PerlicaSyncStatus.revoked);
    expect(session.hasUnresolvedTurns, isFalse);
    expect(store.saves, isEmpty);
    await expectLater(session.rememberPeerReference(_peer), throwsStateError);
    gate.release.complete();
    await Future.wait([read, bind, revoke]);
    expect(store.saves.single.peer, isNull);
    expect((await store.inspect()).queue, isEmpty);
    await expectLater(session.rememberPeerReference(_peer), throwsStateError);
    await expectLater(session.rememberPeerReference(_other), throwsStateError);
  });

  test('revoke after binding save starts waits for erase and never reactivates', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    final save = store.saveGate = _Gate();
    final session = fixture.session();
    final bind = expectLater(session.rememberPeerReference(_peer), throwsStateError);
    await save.entered.future;
    final revoke = session.revoke();
    expect(store.saves, hasLength(1));
    expect(session.snapshot.status, PerlicaSyncStatus.revoked);
    await expectLater(session.refresh(), throwsStateError);
    save.release.complete();
    await Future.wait([bind, revoke]);
    expect(store.saves.map((state) => state.peer), [_peer, null]);
    expect((await store.inspect()).queue, isEmpty);
    expect(session.hasUnresolvedTurns, isFalse);
    expect(session.snapshot.status, PerlicaSyncStatus.revoked);
  });

  test('failed revoke still fences; no new binding can overwrite the failure', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    final session = fixture.session();
    await session.restorePeerReference();
    store.failSave = true;
    await expectLater(session.revoke(), throwsStateError);
    store.failSave = false;
    await expectLater(session.rememberPeerReference(_other), throwsStateError);
    expect(store.saves.single.peer, isNull);
    expect((await store.inspect()).queue, [_turn]);
    expect(session.snapshot.status, PerlicaSyncStatus.revoked);
  });

  test('disconnect during cold binding load stops it without discarding the queue', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    final gate = store.loadGate = _Gate();
    final session = fixture.session();
    final bind = expectLater(session.rememberPeerReference(_peer), throwsStateError);
    await gate.entered.future;
    session.disconnect();
    gate.release.complete();
    await bind;
    expect(store.saves, isEmpty);
    expect((await store.inspect()).queue, [_turn]);
    await expectLater(session.refresh(), throwsStateError);
    await session.rememberPeerReference(_peer);
    expect(store.loads, 1);
    expect(session.hasUnresolvedTurns, isTrue);
  });

  test('lease expiry during a same-generation save prevents reactivation', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    final session = fixture.session();
    await session.restorePeerReference();
    await session.refresh();
    final save = store.saveGate = _Gate();
    final bind = expectLater(session.rememberPeerReference(_peer), throwsStateError);
    await save.entered.future;
    fixture.now = 100;
    expect(session.snapshot.status, PerlicaSyncStatus.expired);
    save.release.complete();
    await bind;
    expect((await store.inspect()).queue, [_turn]);
    await expectLater(session.rememberPeerReference(_peer), throwsStateError);
    await expectLater(session.refresh(), throwsStateError);
    await session.rememberPeerReference(_generation(3));
    expect(session.hasUnresolvedTurns, isTrue);
    expect(session.canReviewUnresolved, isFalse);
  });

  test('cold stale generation cannot write; renewal can only read the old ID', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    final session = fixture.session();
    await expectLater(session.rememberPeerReference(_generation(1)), throwsStateError);
    expect(store.saves, isEmpty);
    expect((await store.inspect()).peer, _peer);
    expect((await store.inspect()).queue, [_turn]);
    await session.rememberPeerReference(_generation(3));
    await session.refresh();
    expect(fixture.host.requests.map((r) => r.turnId), [null, _turn.id]);
    expect(fixture.host.requests.last.observedGeneration, 3);
    expect(session.hasUnresolvedTurns, isTrue);
    expect(session.canReviewUnresolved, isFalse);
    final reopened = fixture.session();
    await reopened.rememberPeerReference(_generation(3));
    await reopened.refresh();
    expect(reopened.canReviewUnresolved, isFalse);
  });

  test('cold bind-first inherits exact terminal floor and terminal ID', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    await store.commitSettlement(
      expected: PerlicaSyncPrivateState(_peer, [_turn]),
      next: PerlicaSyncPrivateState(_peer, const []), pendingId: _turn.id,
      terminalTimelineVersion: 4, stillCurrent: () => true, committed: () {},
    );
    final session = fixture.session();
    await session.rememberPeerReference(_peer);
    await session.restorePeerReference();
    expect(session.snapshot.timeline.version, 4);
    expect(await session.flush(_turn.id), PerlicaSyncReplyStatus.duplicate);
    await expectLater(session.refresh(before: 7), throwsStateError);
    expect(fixture.host.requests, isEmpty);
    await expectLater(session.refresh(), throwsStateError); // Host at version 3.
    expect(fixture.host.requests.single.observedTimelineVersion, 4);
    fixture.host.version = 4;
    await session.refresh();
    expect(session.snapshot.timeline.enabled, isTrue);
    expect(await session.queueConfirmedMessage(
      _turn, explicitUserConfirmation: true,
    ), PerlicaSyncReplyStatus.unknown);
    expect(store.saves.single.queue, isEmpty);
  });

  test('invalid persisted terminal floor is a read failure and never overwritten', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    store.floor = -1;
    await expectLater(fixture.session().rememberPeerReference(_other), throwsFormatException);
    expect(store.saves, isEmpty);
    expect((await store.inspect()).queue, [_turn]);
  });

  test('same rebind waits for successful reconciliation without reintroducing ID', () async {
    final fixture = _Fixture();
    final store = fixture.store;
    await store.seed();
    final session = fixture.session();
    await session.restorePeerReference();
    fixture.host.exactResult = PerlicaSyncReplyStatus.applied;
    final save = store.saveGate = _Gate();
    final refresh = expectLater(session.refresh(), throwsStateError);
    await save.entered.future;
    final bind = session.rememberPeerReference(_peer);
    save.release.complete();
    await Future.wait([refresh, bind]);
    expect(store.saves, hasLength(2));
    expect(store.saves.every((state) => state.queue.isEmpty), isTrue);
    expect(session.hasUnresolvedTurns, isFalse);
    expect(await session.flush(_turn.id), PerlicaSyncReplyStatus.duplicate);
  });
}
