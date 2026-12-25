// SPDX-License-Identifier: GPL-3.0-only
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/sync_models.dart';
import 'package:luna/perlica/sync_protocol.dart';
import 'package:luna/perlica/sync_session.dart';

const _peer = PerlicaPeerRef(
  address: 'loopback://synthetic-host',
  identityRef: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
  generation: 1,
);
const _turn = PerlicaConfirmedTurn(
  id: '0123456789abcdef0123456789abcdef',
  user: 'confirmed question',
  observedTimelineVersion: 1,
);
final _saved = PerlicaSavedTurn(
  id: _turn.id, seq: 2, user: _turn.user, assistant: 'host response', at: 123,
);
final _wrong = PerlicaSavedTurn(
  id: _turn.id, seq: 2, user: 'wrong payload', assistant: 'untrusted', at: 123,
);
const _old = PerlicaSavedTurn(
  id: 'ffffffffffffffffffffffffffffffff', seq: 1,
  user: 'old question', assistant: 'old answer', at: 122,
);

typedef _Answer = FutureOr<PerlicaSyncReply> Function(PerlicaSyncRequest);

PerlicaSyncReply _reply(
  PerlicaSyncRequest request,
  int version, {
  PerlicaSyncReplyStatus status = PerlicaSyncReplyStatus.applied,
  List<PerlicaSavedTurn> page = const [],
  PerlicaSavedTurn? turn,
  PerlicaSyncCapability capability = PerlicaSyncCapability.chatOnly,
  String? badIdentity,
  String? badDevice,
  String? badAddress,
  String? badRequest,
  int? badGeneration,
  int issuedAt = 10,
  int expiresAt = 100,
  bool omitLease = false,
  bool forceBody = false,
}) {
  final success = status == PerlicaSyncReplyStatus.applied ||
      status == PerlicaSyncReplyStatus.duplicate;
  return PerlicaSyncReply(
    status: status,
    timeline: PerlicaTimeline(
      enabled: success || forceBody, version: version,
      turns: turn == null ? page : [turn], hasMore: false,
    ),
    requestId: badRequest ?? request.requestId,
    generation: badGeneration ?? request.observedGeneration,
    lease: omitLease ? null : PerlicaSyncLease(
      deviceId: badDevice ?? request.peerRef.deviceId,
      identityRef: badIdentity ?? request.peerRef.identityRef,
      address: badAddress ?? request.fixedAddress,
      generation: request.observedGeneration,
      phase: switch (status) {
        PerlicaSyncReplyStatus.revoked => 'revoked',
        PerlicaSyncReplyStatus.expired => 'expired',
        _ => 'active',
      },
      issuedAt: issuedAt,
      expiresAt: expiresAt,
      capability: capability,
    ),
    turn: turn,
  );
}

class _Protocol implements PerlicaSyncProtocol {
  final requests = <PerlicaSyncRequest>[];
  final answers = <_Answer>[];
  int serial = 0;

  @override
  Future<PerlicaSyncReply> exchange(PerlicaSyncRequest request) async {
    requests.add(request);
    return answers.removeAt(0)(request);
  }
}

PerlicaSyncSession _session(
  _Protocol protocol,
  MemoryPerlicaSyncPrivateStore store, {
  int Function()? clock,
}) => PerlicaSyncSession(
  protocol: protocol,
  privateStore: store,
  requestIdFactory: () => (++protocol.serial).toRadixString(16).padLeft(32, '0'),
  clock: clock ?? () => 20,
);

Future<PerlicaSyncReplyStatus> _send(PerlicaSyncSession session) =>
    session.queueConfirmedMessage(_turn, explicitUserConfirmation: true);

void main() {
  test('cold restore uses bound generation; strict V1 wire and bounded pages', () async {
    final store = MemoryPerlicaSyncPrivateStore();
    await store.savePeer(_peer);
    final protocol = _Protocol()..answers.addAll([
      (request) => _reply(request, 3, page: [_old]),
      (request) => _reply(request, 3, page: [_old]),
    ]);
    final sut = _session(protocol, store);
    await sut.restorePeerReference();
    expect(sut.snapshot.status, PerlicaSyncStatus.offline);
    expect(sut.snapshot.timeline.turns, isEmpty);
    expect((await sut.refresh()).status, PerlicaSyncStatus.connected);
    final wire = protocol.requests.single.toEnvelope();
    expect(wire.keys, [
      'protocolVersion', 'requestId', 'peerRef', 'observedTimelineVersion',
      'after', 'before', 'pageLimit', 'operation', 'turn', 'turnId',
      'fixedAddress', 'observedGeneration',
    ]);
    expect(wire['turn'], isNull);
    expect(wire['turnId'], isNull);
    expect(wire['after'], isNull);
    expect(wire['observedGeneration'], _peer.generation);
    expect(wire['fixedAddress'], _peer.address);
    final peerWire = wire['peerRef']! as Map<String, Object?>;
    expect(peerWire.keys, ['address', 'identityRef', 'deviceId', 'generation']);
    expect(peerWire['generation'], _peer.generation);
    await sut.refresh(before: 17, pageLimit: 100);
    expect(protocol.requests.last.before, 17);
    expect(protocol.requests.last.pageLimit, 100);
    await expectLater(sut.refresh(pageLimit: 201), throwsRangeError);
    await expectLater(sut.refresh(before: perlicaSyncMaxInteger + 1), throwsRangeError);
    expect(protocol.requests, hasLength(2));
  });

  test('drafts and read-only sessions cannot write or queue', () async {
    final store = MemoryPerlicaSyncPrivateStore();
    final protocol = _Protocol()..answers.add((r) => _reply(
      r, 1, capability: PerlicaSyncCapability.readOnly,
    ));
    final sut = _session(protocol, store);
    await sut.rememberPeerReference(_peer);
    await sut.refresh();
    await expectLater(_send(sut), throwsStateError);
    await expectLater(sut.queueConfirmedMessage(
      _turn, explicitUserConfirmation: false,
    ), throwsStateError);
    expect(protocol.requests, hasLength(1));
    expect(await store.loadQueue(), isEmpty);
  });

  test('obvious private and control text never reaches queue or transport', () async {
    final store = MemoryPerlicaSyncPrivateStore();
    final protocol = _Protocol()..answers.add((r) => _reply(r, 1));
    final sut = _session(protocol, store);
    await sut.rememberPeerReference(_peer);
    await sut.refresh();
    expect(isPerlicaSyncUserInput('今天的阅读让我想到了月亮🌙'), isTrue);
    for (final text in ['密码：合成示例', '请清空档案', '邮件内容如下', 'x\u200fy']) {
      await expectLater(sut.queueConfirmedMessage(
        PerlicaConfirmedTurn(id: _turn.id, user: text, observedTimelineVersion: 1),
        explicitUserConfirmation: true,
      ), throwsFormatException);
    }
    expect(await store.loadQueue(), isEmpty);
    expect(protocol.requests, hasLength(1));
  });

  test('append sends only id and user; response requires same id and user', () async {
    final store = MemoryPerlicaSyncPrivateStore();
    final protocol = _Protocol()..answers.addAll([
      (r) => _reply(r, 1, page: [_old]),
      (r) => _reply(r, 2, turn: _saved),
    ]);
    final sut = _session(protocol, store);
    await sut.rememberPeerReference(_peer);
    await sut.refresh();
    expect(await _send(sut), PerlicaSyncReplyStatus.applied);
    final append = protocol.requests.last.toEnvelope();
    expect(append['operation'], 'append');
    expect(append['turn'], {'id': _turn.id, 'user': _turn.user});
    expect(append['turnId'], isNull);
    expect(append['observedTimelineVersion'], 1);
    expect(sut.snapshot.timeline.turns, [_saved]);
    expect(await _send(sut), PerlicaSyncReplyStatus.duplicate);
    expect(await store.loadQueue(), isEmpty);
    expect(protocol.requests, hasLength(2));
  });

  test('committed but dropped reply: cold restart reconciles only by ID', () async {
    final store = MemoryPerlicaSyncPrivateStore();
    final protocol = _Protocol()..answers.addAll([
      (r) => _reply(r, 1, page: [_old]),
      (r) => throw StateError('connection lost after commit'),
      (r) => _reply(r, 2, page: [_old, _saved]),
      (r) => _reply(r, 2, turn: _saved),
    ]);
    final sut = _session(protocol, store);
    await sut.rememberPeerReference(_peer);
    await sut.refresh();
    expect(await _send(sut), PerlicaSyncReplyStatus.unknown);
    expect(sut.snapshot.status, PerlicaSyncStatus.offline);
    expect(sut.snapshot.timeline.turns, isEmpty);
    expect((await store.loadQueue()).single.user, _turn.user);
    final restarted = _session(protocol, store);
    await restarted.restorePeerReference();
    expect(restarted.hasUnresolvedTurns, isTrue);
    expect(await restarted.flush(_turn.id), PerlicaSyncReplyStatus.unknown);
    expect((await restarted.refresh()).timeline.turns, [_old, _saved]);
    expect(restarted.hasUnresolvedTurns, isFalse);
    expect(await store.loadQueue(), isEmpty);
    expect(protocol.requests.last.turnId, _turn.id);
    expect(protocol.requests.last.turn, isNull);
    expect(protocol.requests.where((r) => r.operation == PerlicaSyncOperation.append), hasLength(1));
  });

  test('not found while outcome unknown does not authorize a resend', () async {
    final store = MemoryPerlicaSyncPrivateStore();
    final protocol = _Protocol()..answers.addAll([
      (r) => _reply(r, 1),
      (r) => _reply(r, 1, status: PerlicaSyncReplyStatus.unknown),
      (r) => _reply(r, 1),
      (r) => _reply(r, 1, status: PerlicaSyncReplyStatus.notFound),
    ]);
    final sut = _session(protocol, store);
    await sut.rememberPeerReference(_peer);
    await sut.refresh();
    expect(await _send(sut), PerlicaSyncReplyStatus.unknown);
    await sut.refresh();
    expect(sut.hasUnresolvedTurns, isTrue);
    expect(await _send(sut), PerlicaSyncReplyStatus.unknown);
    expect(await sut.queueConfirmedMessage(
      PerlicaConfirmedTurn(id: _turn.id, user: 'different', observedTimelineVersion: 1),
      explicitUserConfirmation: true,
    ), PerlicaSyncReplyStatus.conflict);
    expect(protocol.requests, hasLength(4));
  });

  test('mismatched duplicate and by-ID body do not resolve the pending user text', () async {
    final store = MemoryPerlicaSyncPrivateStore();
    final protocol = _Protocol()..answers.addAll([
      (r) => _reply(r, 1),
      (r) => _reply(r, 2, status: PerlicaSyncReplyStatus.duplicate, turn: _wrong),
      (r) => _reply(r, 2),
      (r) => _reply(r, 2, turn: _wrong),
    ]);
    final sut = _session(protocol, store);
    await sut.rememberPeerReference(_peer);
    await sut.refresh();
    expect(await _send(sut), PerlicaSyncReplyStatus.unknown);
    await expectLater(sut.refresh(), throwsStateError);
    expect(sut.snapshot.timeline.turns, isEmpty);
    expect((await store.loadQueue()).single.user, _turn.user);
  });

  test('new version on by-ID read invalidates prior page, including absence', () async {
    final store = MemoryPerlicaSyncPrivateStore();
    final protocol = _Protocol()..answers.addAll([
      (r) => _reply(r, 1, page: [_old]),
      (r) => _reply(r, 2, status: PerlicaSyncReplyStatus.notFound),
      (r) => _reply(r, 2),
      (r) => _reply(r, 1, page: [_old]),
    ]);
    final sut = _session(protocol, store);
    await sut.rememberPeerReference(_peer);
    await sut.refresh();
    expect(await sut.reconcile(_old.id), PerlicaSyncReplyStatus.notFound);
    expect(sut.snapshot.timeline.turns, isEmpty);
    expect(sut.snapshot.timeline.version, 2);
    expect((await sut.refresh()).timeline.turns, isEmpty);
    await expectLater(sut.refresh(), throwsStateError);
    expect(sut.snapshot.timeline.turns, isEmpty);
  });

  test('same-version host revoke removes queue and bodies before persistence', () async {
    final store = MemoryPerlicaSyncPrivateStore();
    final protocol = _Protocol()..answers.addAll([
      (r) => _reply(r, 1, page: [_old]),
      (r) => _reply(r, 1, status: PerlicaSyncReplyStatus.revoked),
    ]);
    final sut = _session(protocol, store);
    await sut.rememberPeerReference(_peer);
    await sut.refresh();
    expect(await _send(sut), PerlicaSyncReplyStatus.revoked);
    expect(sut.snapshot.status, PerlicaSyncStatus.revoked);
    expect(sut.snapshot.timeline.turns, isEmpty);
    expect(sut.hasUnresolvedTurns, isFalse);
    expect(await store.loadQueue(), isEmpty);
    expect(await store.loadPeer(), isNull);
    await expectLater(sut.refresh(), throwsStateError);
    await expectLater(sut.rememberPeerReference(_peer), throwsStateError);
  });

  test('local revoke wins over late append, synchronously hides text', () async {
    final store = MemoryPerlicaSyncPrivateStore();
    final started = Completer<PerlicaSyncRequest>();
    final delayed = Completer<PerlicaSyncReply>();
    final protocol = _Protocol()..answers.addAll([
      (r) => _reply(r, 1, page: [_old]),
      (r) { started.complete(r); return delayed.future; },
    ]);
    final sut = _session(protocol, store);
    await sut.rememberPeerReference(_peer);
    await sut.refresh();
    final sending = _send(sut);
    final request = await started.future;
    final clearing = sut.revoke();
    expect(sut.snapshot.status, PerlicaSyncStatus.revoked);
    expect(sut.snapshot.timeline.turns, isEmpty);
    expect(sut.hasUnresolvedTurns, isFalse);
    delayed.complete(_reply(request, 2, turn: _saved));
    expect(await sending, PerlicaSyncReplyStatus.unknown);
    await clearing;
    expect(await store.loadQueue(), isEmpty);
    expect(await store.loadPeer(), isNull);
    expect(sut.snapshot.status, PerlicaSyncStatus.revoked);
  });

  test('lease expiration hides bodies and keeps uncertain ID for renewal', () async {
    var now = 20;
    final store = MemoryPerlicaSyncPrivateStore();
    final started = Completer<PerlicaSyncRequest>();
    final delayed = Completer<PerlicaSyncReply>();
    final protocol = _Protocol()..answers.addAll([
      (r) => _reply(r, 1, page: [_old]),
      (r) { started.complete(r); return delayed.future; },
    ]);
    final sut = _session(protocol, store, clock: () => now);
    await sut.rememberPeerReference(_peer);
    await sut.refresh();
    final send = _send(sut);
    final request = await started.future;
    now = 100;
    expect(sut.snapshot.status, PerlicaSyncStatus.expired);
    expect(sut.snapshot.timeline.turns, isEmpty);
    delayed.complete(_reply(request, 2, turn: _saved));
    expect(await send, PerlicaSyncReplyStatus.unknown);
    expect((await store.loadQueue()).single.id, _turn.id);
    await expectLater(sut.refresh(), throwsStateError);
    await expectLater(sut.rememberPeerReference(_peer), throwsStateError);
    expect(protocol.requests, hasLength(2));

    final renewed = PerlicaPeerRef(
      address: _peer.address, identityRef: _peer.identityRef,
      deviceId: _peer.deviceId, generation: 2,
    );
    protocol.answers.addAll([
      (r) => _reply(r, 2, page: [_saved], issuedAt: 100, expiresAt: 200),
      (r) => _reply(r, 2, turn: _saved, issuedAt: 100, expiresAt: 200),
    ]);
    await sut.rememberPeerReference(renewed);
    expect((await sut.refresh()).timeline.turns, [_saved]);
    expect(await store.loadQueue(), isEmpty);
    expect(protocol.requests.last.observedGeneration, 2);
    expect(protocol.requests.last.turnId, _turn.id);
  });

  test('disconnect discards an in-flight read, then same peer may refresh', () async {
    final store = MemoryPerlicaSyncPrivateStore();
    final started = Completer<PerlicaSyncRequest>();
    final delayed = Completer<PerlicaSyncReply>();
    final protocol = _Protocol()..answers.addAll([
      (r) => _reply(r, 1, page: [_old]),
      (r) { started.complete(r); return delayed.future; },
      (r) => _reply(r, 2),
    ]);
    final sut = _session(protocol, store);
    await sut.rememberPeerReference(_peer);
    await sut.refresh();
    final staleRead = sut.refresh();
    final rejected = expectLater(staleRead, throwsStateError);
    final request = await started.future;
    sut.disconnect();
    expect(sut.snapshot.status, PerlicaSyncStatus.offline);
    expect(sut.snapshot.timeline.turns, isEmpty);
    expect((await sut.refresh()).timeline.version, 2);
    delayed.complete(_reply(request, 1, page: [_old]));
    await rejected;
    expect(sut.snapshot.status, PerlicaSyncStatus.connected);
    expect(sut.snapshot.timeline.turns, isEmpty);
  });

  test('different identity at same address cannot inherit cache or late results', () async {
    final other = PerlicaPeerRef(
      address: _peer.address,
      identityRef: 'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
      deviceId: _peer.deviceId, generation: 1,
    );
    final store = MemoryPerlicaSyncPrivateStore();
    final started = Completer<PerlicaSyncRequest>();
    final delayed = Completer<PerlicaSyncReply>();
    final protocol = _Protocol()..answers.addAll([
      (r) => _reply(r, 1, page: [_old]),
      (r) { started.complete(r); return delayed.future; },
      (r) => _reply(r, 0),
    ]);
    final sut = _session(protocol, store);
    await sut.rememberPeerReference(_peer);
    await sut.refresh();
    final send = _send(sut);
    final request = await started.future;
    await sut.rememberPeerReference(other);
    expect(sut.snapshot.timeline.turns, isEmpty);
    await sut.refresh();
    delayed.complete(_reply(request, 2, turn: _saved));
    expect(await send, PerlicaSyncReplyStatus.unknown);
    expect(sut.snapshot.status, PerlicaSyncStatus.connected);
    expect(sut.snapshot.timeline.turns, isEmpty);
    expect((await store.loadPeer())?.identityRef, other.identityRef);
    expect(await store.loadQueue(), isEmpty);
  });

  test('rejects omitted/mismatched correlation, foreign lease, and terminal bodies', () async {
    for (final answer in <_Answer>[
      (r) => _reply(r, 2, badRequest: _turn.id),
      (r) => _reply(r, 2, badGeneration: 0),
      (r) => _reply(r, 2, omitLease: true),
      (r) => _reply(r, 2, badIdentity: 'different'),
      (r) => _reply(r, 2, badDevice: 'different'),
      (r) => _reply(r, 2, badAddress: 'loopback://other'),
      (r) => _reply(r, 2, status: PerlicaSyncReplyStatus.revoked, page: [_old], forceBody: true),
    ]) {
      final protocol = _Protocol()..answers.addAll([
        (r) => _reply(r, 1, page: [_old]), answer,
      ]);
      final sut = _session(protocol, MemoryPerlicaSyncPrivateStore());
      await sut.rememberPeerReference(_peer);
      await sut.refresh();
      await expectLater(sut.refresh(), throwsStateError);
      expect(sut.snapshot.status, PerlicaSyncStatus.offline);
      expect(sut.snapshot.timeline.turns, isEmpty);
    }
  });
}
