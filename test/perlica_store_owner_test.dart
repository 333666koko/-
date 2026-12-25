// SPDX-License-Identifier: GPL-3.0-only
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/sync_models.dart';
import 'package:luna/perlica/sync_protocol.dart';
import 'package:luna/perlica/sync_session.dart';

const _scope = PerlicaSettlementScope(session: 'fixture', revision: 'one', tab: 'app');
const _deployment = 'dddddddddddddddddddddddddddddddd';
const _peer = PerlicaPeerRef(
  address: 'loopback://synthetic-host',
  identityRef: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', generation: 1,
);
const _other = PerlicaPeerRef(
  address: 'loopback://synthetic-other',
  identityRef: 'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee',
  deviceId: 'cccccccccccccccccccccccccccccccc', generation: 1,
);
const _renewed = PerlicaPeerRef(
  address: 'loopback://synthetic-host',
  identityRef: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', generation: 2,
);
const _turn = PerlicaConfirmedTurn(
  id: '11111111111111111111111111111111', user: 'Synthetic original',
  observedTimelineVersion: 2,
);
const _second = PerlicaConfirmedTurn(
  id: '22222222222222222222222222222222', user: 'Synthetic second',
  observedTimelineVersion: 2,
);
const _history = PerlicaSavedTurn(
  id: '33333333333333333333333333333333', seq: 1,
  user: 'Synthetic history', assistant: 'Synthetic response', at: 10,
);

class _Store extends MemoryPerlicaSettlementQueueStore {
  _Store() : super(scope: _scope, deploymentRef: _deployment);
  Completer<void>? entered, release;
  bool failErase = false;

  @override
  Future<void> saveState(PerlicaSyncPrivateState state) async {
    if (state.queue.isNotEmpty && entered != null) {
      entered!.complete();
      entered = null;
      await release!.future;
    }
    if (state.peer == null && failErase) throw StateError('fixture erase failure');
    await super.saveState(state);
  }
}

class _Host implements PerlicaSyncProtocol {
  final requests = <PerlicaSyncRequest>[];
  bool exactApplied = false;
  int version = 2;

  @override
  Future<PerlicaSyncReply> exchange(PerlicaSyncRequest request) async {
    requests.add(request);
    final peer = request.peerRef;
    final append = request.operation == PerlicaSyncOperation.append;
    final id = request.turnId;
    if (append) throw StateError('fixture lost append reply');
    final status = id == null || exactApplied
        ? PerlicaSyncReplyStatus.applied : PerlicaSyncReplyStatus.notFound;
    final saved = id != null && exactApplied ? PerlicaSavedTurn(
      id: id, seq: 2, user: _turn.user, assistant: 'Fixture answer', at: 11,
    ) : null;
    return PerlicaSyncReply(
      requestId: request.requestId, generation: peer.generation, status: status,
      lease: PerlicaSyncLease(
        deviceId: peer.deviceId, identityRef: peer.identityRef, address: peer.address,
        generation: peer.generation, issuedAt: 10, expiresAt: 1000,
        phase: 'active', capability: PerlicaSyncCapability.chatOnly,
      ),
      timeline: PerlicaTimeline(
        enabled: status == PerlicaSyncReplyStatus.applied, version: version,
        turns: id == null ? [_history] : saved == null ? const [] : [saved],
        hasMore: false,
      ),
      turn: saved,
    );
  }

  int get appends => requests.where((r) => r.turn != null).length;
}

class _Fixture {
  _Fixture([PerlicaSyncPrivateStore? store]) : store = store ?? _Store();
  final PerlicaSyncPrivateStore store;
  final host = _Host();
  final token = Object();
  int serial = 0, issues = 0, signs = 0;

  PerlicaSyncSession session() => PerlicaSyncSession(
    protocol: host, privateStore: store, clock: () => 20,
    requestIdFactory: () => (++serial).toRadixString(16).padLeft(32, '0'),
    settlement: PerlicaSyncSettlement(
      scope: _scope, deploymentRef: _deployment,
      activeScope: (_, _, _) => token,
      issueRequest: () async => PerlicaSettlementChallenge(
        requestId: (10000 + ++issues).toRadixString(16).padLeft(32, '0'),
        issuedAt: 20, expiresAt: 900,
      ),
      signRequest: (_) async { signs++; return 'fixture-proof'; },
      resolve: (target, _) async {
        host.version = target.refreshedTimelineVersion + 1;
        return {...target.toReceiptMetadata(PerlicaSettlementTerminal.fenced),
          'signature': 'fixture-signature'};
      },
      verifyReceipt: (_, _) async => true,
    ),
  );

  Future<PerlicaSyncSession> bound() async {
    final a = session();
    await a.rememberPeerReference(_peer);
    await a.refresh();
    return a;
  }
}

Future<PerlicaSyncReplyStatus> _send(PerlicaSyncSession s,
    [PerlicaConfirmedTurn turn = _turn]) =>
    s.queueConfirmedMessage(turn, explicitUserConfirmation: true);

void main() {
  for (final store in <PerlicaSyncPrivateStore>[
    MemoryPerlicaSyncPrivateStore(), _Store(),
  ]) {
    test('stale same-generation bind cannot erase pending: ${store.runtimeType}', () async {
      final f = _Fixture(store);
      final a = await f.bound();
      final b = f.session();
      await b.restorePeerReference();
      await b.refresh();
      expect(await _send(a), PerlicaSyncReplyStatus.unknown);
      expect(b.snapshot.timeline.turns, isEmpty);
      await expectLater(b.rememberPeerReference(_peer), throwsStateError);
      await expectLater(b.revoke(), throwsStateError);
      final durable = await store.loadState();
      expect(durable.queue.single, _turn);
      final cold = f.session();
      await cold.restorePeerReference();
      expect(cold.hasUnresolvedTurns, isTrue);
      await cold.refresh();
      expect(f.host.requests.last.turnId, _turn.id);
      expect(await _send(cold, _second), PerlicaSyncReplyStatus.unknown);
      expect(f.host.appends, 1);
      expect(cold.canReviewUnresolved, store is PerlicaSettlementQueueStore);
    });
  }

  test('overlapping reservations serialize before send; cold load observes publication', () async {
    final f = _Fixture();
    final store = f.store as _Store;
    final a = await f.bound(), b = f.session();
    await b.restorePeerReference();
    await b.refresh();
    final entered = store.entered = Completer<void>();
    final release = store.release = Completer<void>();
    final first = _send(a);
    await entered.future;
    expect(f.host.appends, 0);
    await expectLater(_send(b, _second), throwsStateError);
    await expectLater(b.revoke(), throwsStateError);
    final c = f.session();
    final restore = c.restorePeerReference();
    expect(c.hasUnresolvedTurns, isFalse);
    release.complete();
    await restore;
    expect(await first, PerlicaSyncReplyStatus.unknown);
    expect(c.hasUnresolvedTurns, isTrue);
    expect((await store.loadState()).queue.single, _turn);
    expect(f.host.appends, 1);
  });

  test('old generation and stale revoke cannot roll back or clear current binding', () async {
    final f = _Fixture();
    final a = await f.bound();
    final b = f.session();
    await b.restorePeerReference();
    expect(await _send(a), PerlicaSyncReplyStatus.unknown);
    await a.rememberPeerReference(_renewed);
    await expectLater(b.rememberPeerReference(_peer), throwsStateError);
    await expectLater(b.revoke(), throwsStateError);
    final cold = f.session();
    await expectLater(cold.rememberPeerReference(_peer), throwsStateError);
    await cold.rememberPeerReference(_renewed);
    await cold.refresh();
    expect(cold.hasUnresolvedTurns, isTrue);
    expect(cold.canReviewUnresolved, isFalse);
    expect(f.host.requests.last.peerRef.generation, 2);
    await cold.rememberPeerReference(_other);
    await expectLater(a.revoke(), throwsStateError);
    expect((await f.store.loadState()).peer, _other);
    expect((await f.store.loadState()).queue, isEmpty);
    expect(f.host.appends, 1);
  });

  test('confirmed erase fences all owners, but allows a fresh unrelated binding', () async {
    final f = _Fixture();
    final a = await f.bound();
    final b = f.session();
    await b.restorePeerReference();
    await b.refresh();
    final erase = a.revoke();
    expect(b.snapshot.timeline.enabled, isFalse);
    await erase;
    await expectLater(b.rememberPeerReference(_peer), throwsStateError);
    final c = f.session();
    await c.restorePeerReference();
    await expectLater(c.rememberPeerReference(_renewed), throwsStateError);
    await c.rememberPeerReference(_other);
    await c.refresh();
    expect(c.snapshot.timeline.enabled, isTrue);
    await expectLater(a.revoke(), throwsStateError);
    expect((await f.store.loadState()).peer, _other);
  });

  test('failed erase fences a cold contender until explicit erase retry succeeds', () async {
    final f = _Fixture();
    final a = await f.bound();
    final store = f.store as _Store;
    store.failErase = true;
    await expectLater(a.revoke(), throwsStateError);
    final b = f.session();
    await expectLater(b.restorePeerReference(), throwsStateError);
    await expectLater(b.rememberPeerReference(_other), throwsStateError);
    store.failErase = false;
    await a.revoke();
    final cold = f.session();
    await cold.rememberPeerReference(_other);
    expect((await store.loadState()).peer, _other);
  });

  test('ordinary exact-ID removal fences a stale pending snapshot', () async {
    final f = _Fixture();
    final a = await f.bound();
    expect(await _send(a), PerlicaSyncReplyStatus.unknown);
    final b = f.session();
    await b.restorePeerReference();
    f.host.exactApplied = true;
    await a.refresh();
    await expectLater(b.rememberPeerReference(_peer), throwsStateError);
    expect((await f.store.loadState()).queue, isEmpty);
    final c = f.session();
    await c.restorePeerReference();
    expect(c.hasUnresolvedTurns, isFalse);
    expect(f.host.appends, 1);
  });

  test('settlement publication fences a concurrent approval and permits cold continuation', () async {
    final f = _Fixture();
    final store = f.store as _Store;
    await store.saveState(PerlicaSyncPrivateState(_peer, [_turn]));
    final a = f.session(), b = f.session();
    await a.restorePeerReference();
    await b.restorePeerReference();
    await a.refresh();
    await b.refresh();
    expect(a.canReviewUnresolved, isTrue);
    expect(b.canReviewUnresolved, isTrue);
    final entered = Completer<void>(), choice = Completer<bool>();
    final abandoned = b.reviewUnresolved(confirmOwner: () {
      entered.complete();
      return choice.future;
    });
    await entered.future;
    expect(await a.reviewUnresolved(confirmOwner: () async => true),
        PerlicaSettlementResult.resolved);
    expect(await abandoned, PerlicaSettlementResult.unknown);
    choice.complete(true);
    expect(f.signs, 1);
    expect(f.host.appends, 0);
    expect(store.isSettlementTerminal(_turn.id), isTrue);
    expect((await store.loadState()).queue, isEmpty);
    await expectLater(b.rememberPeerReference(_peer), throwsStateError);
    final cold = f.session();
    await cold.restorePeerReference();
    expect(await cold.flush(_turn.id), PerlicaSyncReplyStatus.duplicate);
    await cold.refresh();
    expect(cold.snapshot.timeline.enabled, isTrue);
  });
}
