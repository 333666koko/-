// SPDX-License-Identifier: GPL-3.0-only
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/sync_models.dart';
import 'package:luna/perlica/sync_protocol.dart';
import 'package:luna/perlica/sync_session.dart';

const _scope = PerlicaSettlementScope(
  session: 'synthetic-session', revision: 'synthetic-revision', tab: 'tab-1',
);
const _deployment = 'dddddddddddddddddddddddddddddddd';
const _peer = PerlicaPeerRef(
  address: 'loopback://synthetic-host',
  identityRef: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
  generation: 1,
);
const _renewed = PerlicaPeerRef(
  address: 'loopback://synthetic-host',
  identityRef: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
  generation: 2,
);
const _rebound = PerlicaPeerRef(
  address: 'loopback://different-host',
  identityRef: 'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee',
  deviceId: 'cccccccccccccccccccccccccccccccc',
  generation: 1,
);
const _turn = PerlicaConfirmedTurn(
  id: '0123456789abcdef0123456789abcdef', user: 'Original synthetic text',
  observedTimelineVersion: 2,
);
const _other = PerlicaConfirmedTurn(
  id: '55555555555555555555555555555555', user: 'Other synthetic text',
  observedTimelineVersion: 3,
);
const _history = PerlicaSavedTurn(
  id: 'ffffffffffffffffffffffffffffffff', seq: 1,
  user: 'A page entry', assistant: 'An unrelated host reply', at: 9,
);

class _Host implements PerlicaSyncProtocol {
  var version = 3;
  int? byIdVersion;
  var capability = PerlicaSyncCapability.chatOnly;
  var resultById = PerlicaSyncReplyStatus.notFound;
  var appendReply = PerlicaSyncReplyStatus.unknown;
  final operations = <PerlicaSyncRequest>[];
  var serial = 0;

  @override
  Future<PerlicaSyncReply> exchange(PerlicaSyncRequest request) async {
    operations.add(request);
    final peer = request.peerRef;
    final status = switch (request.operation) {
      PerlicaSyncOperation.append => appendReply,
      PerlicaSyncOperation.read when request.turnId != null => resultById,
      _ => PerlicaSyncReplyStatus.applied,
    };
    final success = status == PerlicaSyncReplyStatus.applied;
    final id = request.turnId ?? request.turn?.id;
    final turn = id == null || !success ? null : PerlicaSavedTurn(
      id: id, seq: 2, user: request.turn?.user ?? _turn.user,
      assistant: 'A host reply to the selected ID', at: 10,
    );
    return PerlicaSyncReply(
      requestId: request.requestId,
      generation: peer.generation,
      lease: PerlicaSyncLease(
        deviceId: peer.deviceId, identityRef: peer.identityRef,
        address: peer.address, generation: peer.generation,
        phase: 'active', issuedAt: 10, expiresAt: 60010,
        capability: capability,
      ),
      status: status,
      timeline: PerlicaTimeline(
        enabled: success,
        version: request.turnId == null ? version : byIdVersion ?? version,
        turns: turn != null ? [turn] : success ? [_history] : const [],
        hasMore: false,
      ),
      turn: turn,
    );
  }

  int get appends => operations.where((op) => op.turn != null).length;
}

class _Store extends MemoryPerlicaSettlementQueueStore {
  _Store({super.scope = _scope, super.deploymentRef = _deployment});

  bool failBeforeCommit = false;
  Completer<void>? entered;
  Completer<void>? release;

  @override
  Future<void> commitSettlement({
    required PerlicaSyncPrivateState expected,
    required PerlicaSyncPrivateState next,
    required String pendingId,
    required int terminalTimelineVersion,
    required bool Function() stillCurrent,
    required void Function() committed,
  }) async {
    entered?.complete();
    final gate = release;
    if (gate != null) await gate.future;
    if (failBeforeCommit) throw StateError('fixture storage failure');
    await super.commitSettlement(
      expected: expected, next: next, pendingId: pendingId,
      terminalTimelineVersion: terminalTimelineVersion,
      stillCurrent: stillCurrent, committed: committed,
    );
  }
}

class _Fixture {
  _Fixture({PerlicaSyncPrivateStore? store}) : store = store ?? _Store();

  final PerlicaSyncPrivateStore store;
  final host = _Host();
  Object? scopeToken = Object();
  var now = 20;
  var issues = 0, signs = 0, resolves = 0, verifications = 0;
  int challengeLifetime = 5000;
  PerlicaSettlementTerminal terminal = PerlicaSettlementTerminal.fenced;
  PerlicaSettlementTarget? lastTarget;
  String? fixedRequestId;
  String? proof;
  bool validSignature = true;
  Future<void> Function()? beforeSign;
  Future<void> Function()? beforeResolve;
  void Function(Map<String, Object?>)? mutateReceipt;

  PerlicaSyncSession newSession({bool enable = true, PerlicaSettlementScope scope = _scope}) =>
      PerlicaSyncSession(
        protocol: host,
        privateStore: store,
        clock: () => now,
        requestIdFactory: () => (++host.serial).toRadixString(16).padLeft(32, '0'),
        settlement: enable ? PerlicaSyncSettlement(
          scope: scope,
          deploymentRef: _deployment,
          activeScope: (_, _, _) => scopeToken,
          issueRequest: () async {
            issues++;
            return PerlicaSettlementChallenge(
              requestId: fixedRequestId ?? (500 + issues).toRadixString(16).padLeft(32, 'a'),
              issuedAt: now, expiresAt: now + challengeLifetime,
            );
          },
          signRequest: (target) async {
            signs++;
            lastTarget = target;
            await beforeSign?.call();
            return proof ?? 'fixture-proof';
          },
          resolve: (target, deviceProof) async {
            resolves++;
            expect(deviceProof, 'fixture-proof');
            await beforeResolve?.call();
            final receipt = {
              ...target.toReceiptMetadata(terminal),
              'signature': 'fixture-signature',
            };
            host.version = receipt['terminalTimelineVersion']! as int;
            mutateReceipt?.call(receipt);
            return receipt;
          },
          verifyReceipt: (target, receipt) async {
            verifications++;
            expect(identical(lastTarget, target), isTrue);
            expect(receipt['signature'], 'fixture-signature');
            return validSignature;
          },
        ) : null,
      );

  Future<PerlicaSyncSession> recover({
    List<PerlicaConfirmedTurn> queue = const [_turn],
    bool enable = true,
    PerlicaSettlementScope scope = _scope,
    bool refresh = true,
  }) async {
    await store.saveState(PerlicaSyncPrivateState(_peer, queue));
    final session = newSession(enable: enable, scope: scope);
    await session.restorePeerReference();
    if (refresh) await session.refresh();
    return session;
  }
}

Future<PerlicaSettlementResult> _approve(PerlicaSyncSession session) =>
    session.reviewUnresolved(confirmOwner: () async => true);

void main() {
  test('cold restore: exact wire target, stable receipt, refresh, terminal ID', () async {
    final fixture = _Fixture();
    final session = await fixture.recover(refresh: false);
    expect(session.canReviewUnresolved, isFalse);
    await session.refresh();
    expect(fixture.host.operations.map((r) => r.turnId), [null, _turn.id]);
    expect(session.canReviewUnresolved, isTrue);
    expect(await session.reviewUnresolved(confirmOwner: () async {
      expect(session.canReviewUnresolved, isFalse);
      expect(session.canConfirmUnresolved, isTrue);
      return true;
    }), PerlicaSettlementResult.resolved);
    final target = fixture.lastTarget!;
    expect(target.toSignedRequest().keys, ['type', 'target']);
    expect(target.toWire().keys, [
      'requestId', 'pendingId', 'scope', 'peerRef', 'deploymentRef', 'user',
      'sentTimelineVersion', 'refreshedTimelineVersion',
    ]);
    expect(target.toWire()['scope'], {
      'session': _scope.session, 'persona': 'perlica',
      'revision': _scope.revision, 'tab': _scope.tab,
    });
    expect(target.user, _turn.user);
    expect(target.pendingId, _turn.id);
    expect(target.sentTimelineVersion, 2);
    expect(target.refreshedTimelineVersion, 3);
    expect(target.toReceiptMetadata(PerlicaSettlementTerminal.fenced).containsKey('user'), isFalse);
    expect(session.hasUnresolvedTurns, isFalse);
    expect(session.canConfirmUnresolved, isFalse);
    expect(session.snapshot.timeline.enabled, isFalse);
    expect(session.snapshot.timeline.turns, isEmpty);
    expect(session.snapshot.timeline.version, 4);
    expect(await session.flush(_turn.id), PerlicaSyncReplyStatus.duplicate);
    await expectLater(session.refresh(before: 7), throwsStateError);
    expect(await session.queueConfirmedMessage(
      _other, explicitUserConfirmation: true,
    ), PerlicaSyncReplyStatus.stale);
    expect(fixture.host.appends, 0);
    await session.refresh();
    expect(session.snapshot.timeline.enabled, isTrue);
    final reopened = fixture.newSession();
    await reopened.restorePeerReference();
    await expectLater(reopened.refresh(before: 7), throwsStateError);
    await reopened.refresh();
    expect(await reopened.flush(_turn.id), PerlicaSyncReplyStatus.duplicate);
    expect(await reopened.queueConfirmedMessage(PerlicaConfirmedTurn(
      id: _turn.id, user: _turn.user, observedTimelineVersion: 4,
    ), explicitUserConfirmation: true), PerlicaSyncReplyStatus.unknown);
    expect(fixture.host.appends, 0);
    fixture.host.appendReply = PerlicaSyncReplyStatus.applied;
    expect(await reopened.queueConfirmedMessage(PerlicaConfirmedTurn(
      id: _other.id, user: _other.user, observedTimelineVersion: 4,
    ), explicitUserConfirmation: true), PerlicaSyncReplyStatus.applied);
    expect(fixture.host.appends, 1);
  });

  test('same-process unknown append requires an explicit latest refresh', () async {
    final fixture = _Fixture()..host.version = 2;
    final session = fixture.newSession();
    await session.rememberPeerReference(_peer);
    await session.refresh();
    expect(await session.queueConfirmedMessage(
      _turn, explicitUserConfirmation: true,
    ), PerlicaSyncReplyStatus.unknown);
    expect(session.canReviewUnresolved, isFalse);
    expect(await session.reconcile(_turn.id), PerlicaSyncReplyStatus.notFound);
    expect(session.canReviewUnresolved, isFalse);
    await session.refresh(before: 9);
    expect(session.canReviewUnresolved, isFalse);
    await session.refresh();
    expect(session.canReviewUnresolved, isTrue);
    expect(await _approve(session), PerlicaSettlementResult.resolved);
    expect(fixture.host.appends, 1);
  });

  test('unavailable adapter, wallet, scope, lease, nonlatest or non-single evidence', () async {
    final wrongScope = PerlicaSettlementScope(
      session: _scope.session, revision: _scope.revision, tab: 'other-tab',
    );
    final fixtures = [
      (_Fixture(), false, _scope, const [_turn]),
      (_Fixture(store: MemoryPerlicaSyncPrivateStore()), true, _scope, const [_turn]),
      (_Fixture(), true, wrongScope, const [_turn]),
      (_Fixture()..scopeToken = null, true, _scope, const [_turn]),
      (_Fixture()..host.capability = PerlicaSyncCapability.readOnly, true, _scope, const [_turn]),
      (_Fixture()..host.resultById = PerlicaSyncReplyStatus.unknown, true, _scope, const [_turn]),
      (_Fixture(), true, _scope, const [_turn, _other]),
    ];
    for (final (fixture, enable, scope, queue) in fixtures) {
      final session = await fixture.recover(enable: enable, scope: scope, queue: queue);
      expect(session.hasUnresolvedTurns, isTrue);
      expect(await session.reviewUnresolved(confirmOwner: () async {
        fail('an ineligible item must not ask');
      }), PerlicaSettlementResult.unavailable);
      expect(fixture.issues, 0);
      expect((await fixture.store.loadState()).queue, hasLength(queue.length));
    }

    final changed = _Fixture();
    final session = await changed.recover();
    expect(session.canReviewUnresolved, isTrue);
    await session.refresh(before: 7);
    expect(session.canReviewUnresolved, isFalse);
    changed.host.byIdVersion = 4;
    // A reply from a newer version kills the previous latest page; the
    // fallback page cannot be accepted if it rolls back from version 4.
    await expectLater(session.refresh(), throwsStateError);
    expect(session.canReviewUnresolved, isFalse);
  });

  test('new generation cannot gain settlement provenance, even on reopen', () async {
    final fixture = _Fixture();
    final first = await fixture.recover();
    expect(first.canReviewUnresolved, isTrue);
    await first.rememberPeerReference(_renewed);
    await first.refresh();
    expect(await _approve(first), PerlicaSettlementResult.unavailable);
    expect(first.hasUnresolvedTurns, isTrue);
    final second = fixture.newSession();
    await second.restorePeerReference();
    await second.refresh();
    expect(await _approve(second), PerlicaSettlementResult.unavailable);
    expect(second.hasUnresolvedTurns, isTrue);
    expect(fixture.issues, 0);
  });

  test('decline, concurrent review, and challenge replay never sign', () async {
    final fixture = _Fixture()..fixedRequestId = '99999999999999999999999999999999';
    final session = await fixture.recover();
    final entered = Completer<void>(), choice = Completer<bool>();
    final first = session.reviewUnresolved(confirmOwner: () {
      entered.complete();
      return choice.future;
    });
    await entered.future;
    expect(await _approve(session), PerlicaSettlementResult.unavailable);
    choice.complete(false);
    expect(await first, PerlicaSettlementResult.declined);
    expect(session.hasUnresolvedTurns, isTrue);
    expect(await _approve(session), PerlicaSettlementResult.unknown);
    expect(fixture.issues, 2);
    expect(fixture.signs, 0);
    expect(fixture.host.appends, 0);
  });

  test('scope or challenge changes inside the choice invalidate approval', () async {
    for (final change in <void Function(_Fixture)>[
      (fixture) => fixture.scopeToken = Object(),
      (fixture) => fixture.now += fixture.challengeLifetime,
      (fixture) => fixture.now = 60010,
    ]) {
      final fixture = _Fixture();
      final session = await fixture.recover();
      expect(await session.reviewUnresolved(confirmOwner: () async {
        change(fixture);
        expect(session.canConfirmUnresolved, isFalse);
        return true;
      }), PerlicaSettlementResult.unknown);
      expect(fixture.signs, 0);
      expect(fixture.host.appends, 0);
      expect(session.snapshot.timeline.turns, isEmpty);
      expect((await fixture.store.loadState()).queue.single.id, _turn.id);
    }
  });

  test('background during confirmation returns without sending or late publish', () async {
    final fixture = _Fixture();
    final session = await fixture.recover();
    final entered = Completer<void>(), choice = Completer<bool>();
    final review = session.reviewUnresolved(confirmOwner: () {
      entered.complete();
      return choice.future;
    });
    await entered.future;
    session.disconnect();
    expect(await review, PerlicaSettlementResult.unknown);
    choice.complete(true);
    expect(fixture.signs, 0);
    expect(session.snapshot.timeline.turns, isEmpty);
    expect((await fixture.store.loadState()).queue.single.id, _turn.id);
  });

  test('invalid signature, wrong exact metadata and storage failure keep item', () async {
    for (final setup in <void Function(_Fixture)>[
      (f) => f.proof = 'invalid proof',
      (f) => f.beforeSign = () async => throw StateError('fixture signing failure'),
      (f) => f.validSignature = false,
      (f) => f.mutateReceipt = (r) => r['pendingId'] = _other.id,
      (f) => f.mutateReceipt = (r) => r['sentTimelineVersion'] = 2.0,
      (f) => f.mutateReceipt = (r) => r['refreshedTimelineVersion'] = 2,
      (f) => f.mutateReceipt = (r) => r['terminalTimelineVersion'] = 3,
      (f) => f.mutateReceipt = (r) => r['deploymentRef'] = _other.id,
      (f) => f.mutateReceipt = (r) => r['scope'] = {..._scope.toWire(), 'tab': 'other'},
      (f) => f.mutateReceipt = (r) => r['peerRef'] = {
        ...(r['peerRef']! as Map<String, Object?>), 'generation': 2,
      },
      (f) => f.mutateReceipt = (r) => r['user'] = _turn.user,
      (f) => (f.store as _Store).failBeforeCommit = true,
    ]) {
      final fixture = _Fixture();
      setup(fixture);
      final session = await fixture.recover();
      expect(await _approve(session), PerlicaSettlementResult.unknown);
      expect(session.hasUnresolvedTurns, isTrue);
      expect(session.canReviewUnresolved, isFalse);
      expect(session.snapshot.timeline.turns, isEmpty);
      expect((await fixture.store.loadState()).queue.single.id, _turn.id);
      expect(fixture.host.appends, 0);
    }
  });

  test('guarded asynchronous commit cannot remove on background, revoke, or rebind', () async {
    for (final interrupt in <Future<void> Function(PerlicaSyncSession)>[
      (session) async => session.disconnect(),
      (session) => session.revoke(),
      (session) => session.rememberPeerReference(_rebound),
    ]) {
      final store = _Store()
        ..entered = Completer<void>()
        ..release = Completer<void>();
      final fixture = _Fixture(store: store);
      final session = await fixture.recover();
      final review = _approve(session);
      await store.entered!.future;
      final leaving = interrupt(session);
      expect(await review, PerlicaSettlementResult.unknown);
      expect(session.snapshot.timeline.turns, isEmpty);
      expect(store.isSettlementTerminal(_turn.id), isFalse);
      store.release!.complete();
      await leaving;
      final state = await store.loadState();
      if (state.peer?.address == _peer.address) {
        expect(state.queue.single.id, _turn.id);
      } else {
        // The explicit normal revoke/rebind is not an outcome settlement.
        expect(state.queue, isEmpty);
      }
      expect(store.isSettlementTerminal(_turn.id), isFalse);
      expect(fixture.host.appends, 0);
    }
  });

  test('all signed terminal classes resolve only the one selected item', () async {
    for (final terminal in [
      PerlicaSettlementTerminal.reconciledSaved,
      PerlicaSettlementTerminal.reconciledTombstone,
    ]) {
      final fixture = _Fixture()..terminal = terminal;
      final session = await fixture.recover();
      expect(await _approve(session), PerlicaSettlementResult.resolved);
      expect(session.snapshot.timeline.version, 3);
      expect(session.snapshot.timeline.turns, isEmpty);
      expect((await fixture.store.loadState()).queue, isEmpty);
      expect(fixture.host.appends, 0);
    }
  });
}
