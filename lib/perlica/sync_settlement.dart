// SPDX-License-Identifier: GPL-3.0-only
import 'sync_models.dart';
import 'sync_protocol.dart';

/// The result of an explicit, single-pending outcome fence review.
///
/// `resolved` means that a terminal receipt was independently verified and
/// the local queue removal was durably committed.  It does not mean that the
/// original operation did not run, and it does not grant a new lease.
enum PerlicaSettlementResult { resolved, declined, unavailable, unknown }

/// Terminal values used by `device/settlement.mjs`.
enum PerlicaSettlementTerminal {
  fenced('fenced'),
  reconciledSaved('reconciled-saved'),
  reconciledTombstone('reconciled-tombstone');

  const PerlicaSettlementTerminal(this.wireName);
  final String wireName;

  static PerlicaSettlementTerminal? fromWire(Object? value) {
    for (final terminal in values) {
      if (terminal.wireName == value) return terminal;
    }
    return null;
  }
}

final _settlementTextBreak = RegExp(
  r'[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]',
  unicode: true,
);
final _settlementSignature = RegExp(r'^[A-Za-z0-9_-]{11,96}$');

bool _settlementText(Object? value, int maximum) =>
    value is String &&
    value.trim().isNotEmpty &&
    value.length <= maximum &&
    !_settlementTextBreak.hasMatch(value);

/// Exact scope fields consumed by `device/settlement.mjs`.
final class PerlicaSettlementScope {
  const PerlicaSettlementScope({
    required this.session,
    required this.revision,
    required this.tab,
  });

  final String session;
  final String revision;
  final String tab;

  bool get isValid =>
      _settlementText(session, 256) && session.trim() == session &&
      _settlementText(revision, 256) && revision.trim() == revision &&
      _settlementText(tab, 256) && tab.trim() == tab;

  Map<String, Object?> toWire() => <String, Object?>{
    'session': session,
    'persona': 'perlica',
    'revision': revision,
    'tab': tab,
  };

  @override
  bool operator ==(Object other) =>
      other is PerlicaSettlementScope &&
      other.session == session &&
      other.revision == revision &&
      other.tab == tab;

  @override
  int get hashCode => Object.hash(session, revision, tab);
}

/// The one-use host challenge returned before a settlement request is signed.
/// It contains no secret and is not itself permission to settle anything.
final class PerlicaSettlementChallenge {
  const PerlicaSettlementChallenge({
    required this.requestId,
    required this.issuedAt,
    required this.expiresAt,
  });

  final String requestId;
  final int issuedAt;
  final int expiresAt;

  bool get isValid =>
      isPerlicaSyncId(requestId) &&
      isPerlicaSyncInteger(issuedAt) &&
      isPerlicaSyncInteger(expiresAt) &&
      expiresAt > issuedAt && expiresAt - issuedAt <= 60000;
}

/// The exact target shared by the device proof and host receipt.
///
/// Keep this field order and the nested field order unchanged.  The Node
/// authority signs the canonical JSON object with this exact shape.
final class PerlicaSettlementTarget {
  const PerlicaSettlementTarget({
    required this.requestId,
    required this.pendingId,
    required this.scope,
    required this.peerRef,
    required this.deploymentRef,
    required this.user,
    required this.sentTimelineVersion,
    required this.refreshedTimelineVersion,
  });

  final String requestId;
  final String pendingId;
  final PerlicaSettlementScope scope;
  final PerlicaPeerRef peerRef;
  final String deploymentRef;
  final String user;
  final int sentTimelineVersion;
  final int refreshedTimelineVersion;

  bool get isValid =>
      isPerlicaSyncId(requestId) &&
      isPerlicaSyncId(pendingId) &&
      scope.isValid &&
      peerRef.isValid &&
      _settlementText(peerRef.address, 256) &&
      isPerlicaSyncId(deploymentRef) &&
      _settlementText(user, 4000) &&
      isPerlicaSyncInteger(sentTimelineVersion) &&
      isPerlicaSyncInteger(refreshedTimelineVersion) &&
      sentTimelineVersion <= refreshedTimelineVersion;

  Map<String, Object?> toWire() => <String, Object?>{
    'requestId': requestId,
    'pendingId': pendingId,
    'scope': scope.toWire(),
    'peerRef': <String, Object?>{
      'address': peerRef.address,
      'identityRef': peerRef.identityRef,
      'deviceId': peerRef.deviceId,
      'generation': peerRef.generation,
    },
    'deploymentRef': deploymentRef,
    'user': user,
    'sentTimelineVersion': sentTimelineVersion,
    'refreshedTimelineVersion': refreshedTimelineVersion,
  };

  Map<String, Object?> toSignedRequest() => <String, Object?>{
    'type': 'device-settlement-request-v1',
    'target': toWire(),
  };

  Map<String, Object?> toReceiptMetadata(PerlicaSettlementTerminal status) =>
      <String, Object?>{
    'type': 'device-settlement-receipt-v1',
    'requestId': requestId,
    'pendingId': pendingId,
    'scope': scope.toWire(),
    'peerRef': <String, Object?>{
      'address': peerRef.address,
      'identityRef': peerRef.identityRef,
      'deviceId': peerRef.deviceId,
      'generation': peerRef.generation,
    },
    'deploymentRef': deploymentRef,
    'sentTimelineVersion': sentTimelineVersion,
    'refreshedTimelineVersion': refreshedTimelineVersion,
    'terminalTimelineVersion': refreshedTimelineVersion +
        (status == PerlicaSettlementTerminal.fenced ? 1 : 0),
    'status': status.wireName,
  };
}

class PerlicaSettlementReceipt {
  const PerlicaSettlementReceipt({
    required this.status,
    required this.terminalTimelineVersion,
    required this.signature,
    required this.raw,
  });

  final PerlicaSettlementTerminal status;
  final int terminalTimelineVersion;
  final String signature;
  final Map<String, Object?> raw;

  /// Strictly validates the complete metadata against the already reserved
  /// target.  Cryptographic verification remains an injected adapter concern.
  static PerlicaSettlementReceipt? parse(
    PerlicaSettlementTarget target,
    Map<String, Object?> raw,
  ) {
    const keys = <String>[
      'type',
      'requestId',
      'pendingId',
      'scope',
      'peerRef',
      'deploymentRef',
      'sentTimelineVersion',
      'refreshedTimelineVersion',
      'terminalTimelineVersion',
      'status',
      'signature',
    ];
    if (!target.isValid || raw.length != keys.length ||
        keys.any((key) => !raw.containsKey(key))) return null;
    final status = PerlicaSettlementTerminal.fromWire(raw['status']);
    final terminalVersion = raw['terminalTimelineVersion'];
    final signature = raw['signature'];
    if (status == null || terminalVersion is! int ||
        !isPerlicaSyncInteger(terminalVersion) || signature is! String ||
        _settlementSignature.firstMatch(signature)?.end != signature.length) {
      return null;
    }
    final expectedVersion = target.refreshedTimelineVersion +
        (status == PerlicaSettlementTerminal.fenced ? 1 : 0);
    if (terminalVersion != expectedVersion ||
        !isPerlicaSyncInteger(expectedVersion)) return null;
    final expected = target.toReceiptMetadata(status);
    for (final key in expected.keys) {
      if (!_sameWireValue(raw[key], expected[key])) return null;
    }
    return PerlicaSettlementReceipt(
      status: status,
      terminalTimelineVersion: terminalVersion,
      signature: signature,
      raw: Map<String, Object?>.unmodifiable({
        ...expected,
        'scope': Map<String, Object?>.unmodifiable(target.scope.toWire()),
        'peerRef': Map<String, Object?>.unmodifiable(
          expected['peerRef']! as Map<String, Object?>,
        ),
        'signature': signature,
      }),
    );
  }
}

bool _sameWireValue(Object? a, Object? b) {
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final entry in b.entries) {
      if (!a.containsKey(entry.key) || !_sameWireValue(a[entry.key], entry.value)) {
        return false;
      }
    }
    return true;
  }
  if (b is int) return a is int && a == b;
  if (b is String) return a is String && a == b;
  return false;
}

typedef PerlicaSettlementActiveScope = Object? Function(
  PerlicaSettlementScope scope,
  PerlicaPeerRef peer,
  PerlicaSyncLease lease,
);
typedef PerlicaSettlementIssueRequest =
    Future<PerlicaSettlementChallenge> Function();
typedef PerlicaSettlementSignRequest =
    Future<String> Function(PerlicaSettlementTarget target);
typedef PerlicaSettlementResolve = Future<Map<String, Object?>> Function(
  PerlicaSettlementTarget target,
  String deviceProof,
);
typedef PerlicaSettlementVerifyReceipt = Future<bool> Function(
  PerlicaSettlementTarget target,
  Map<String, Object?> receipt,
);

/// A deliberately narrow, explicitly injected trusted adapter.  It is a
/// composition boundary only; it implements no crypto, transport, storage or
/// host authority itself. [activeScope] is a trusted synchronous check for the
/// exact current scope/peer/lease, returning an identity token which changes on
/// every scope invalidation. [resolve] uses an independent host confirmation;
/// it receives no approval boolean from the device. [verifyReceipt] must check
/// the signature using a host key independently pinned to this deployment.
final class PerlicaSyncSettlement {
  PerlicaSyncSettlement({
    required this.scope,
    required this.deploymentRef,
    required this.activeScope,
    required this.issueRequest,
    required this.signRequest,
    required this.resolve,
    required this.verifyReceipt,
    this.enabled = true,
  });

  final PerlicaSettlementScope scope;
  final String deploymentRef;
  final PerlicaSettlementActiveScope activeScope;
  final PerlicaSettlementIssueRequest issueRequest;
  final PerlicaSettlementSignRequest signRequest;
  final PerlicaSettlementResolve resolve;
  final PerlicaSettlementVerifyReceipt verifyReceipt;
  final bool enabled;

  bool get isConfigured =>
      enabled && scope.isValid && isPerlicaSyncId(deploymentRef);
}

/// A storage boundary with a real conditional/atomic publication operation.
/// The ordinary `PerlicaSyncPrivateStore` deliberately does not imply this
/// capability: an async save alone cannot safely remove an unknown item after
/// a lease or binding changes. A session also serializes this operation with
/// its ordinary saves and loads across sessions sharing the same store object
/// in one isolate. That fence does not replace the conditional commit contract.
abstract interface class PerlicaSettlementQueueStore
    implements PerlicaSyncPrivateStore {
  bool supportsSettlement(
    PerlicaSettlementScope scope,
    String deploymentRef,
  );

  /// True only for a pending item recorded under this exact peer generation.
  bool hasSettlementProvenance(PerlicaPeerRef peer, PerlicaConfirmedTurn turn);

  /// Must survive reopening this scoped store. Neither rebind nor a page read
  /// is permission to resend an already terminal ID.
  bool isSettlementTerminal(String id);

  /// The last verified terminal timeline boundary for this exact peer, also
  /// retained on reopen so a cursor page cannot stand in for a latest refresh.
  int? settlementRefreshFloor(PerlicaPeerRef peer);

  /// Atomically replace the expected queue and mark this one ID terminal.
  /// Check [stillCurrent] immediately before publication, and call [committed]
  /// synchronously once at publication, with no suspension between these three
  /// operations. Refusal or failure before publication must leave storage intact
  /// and must not call [committed]. Errors after publication are not a refusal.
  Future<void> commitSettlement({
    required PerlicaSyncPrivateState expected,
    required PerlicaSyncPrivateState next,
    required String pendingId,
    required int terminalTimelineVersion,
    required bool Function() stillCurrent,
    required void Function() committed,
  });
}

/// Memory-only atomic fixture.  It has no platform I/O and is intentionally
/// unsuitable as a production vault or authority.
class MemoryPerlicaSettlementQueueStore implements PerlicaSettlementQueueStore {
  MemoryPerlicaSettlementQueueStore({required this.scope, required this.deploymentRef});

  final PerlicaSettlementScope scope;
  final String deploymentRef;
  PerlicaSyncPrivateState _state = PerlicaSyncPrivateState(null, const []);
  final _origins = <String, (PerlicaPeerRef, PerlicaConfirmedTurn)>{};
  final _retiredOrigins = <String>{};
  final _terminalIds = <String>{};
  final _refreshFloors = <(String, String, String, int), int>{};

  @override
  Future<PerlicaSyncPrivateState> loadState() async => _state;

  @override
  Future<void> saveState(PerlicaSyncPrivateState state) async {
    final ids = state.queue.map((turn) => turn.id).toSet();
    if (ids.length != state.queue.length ||
        ids.any((id) => _terminalIds.contains(id) || _retiredOrigins.contains(id))) {
      throw StateError('duplicate or retired settlement queue ID');
    }
    for (final turn in state.queue) {
      final origin = _origins[turn.id];
      if (origin != null && !_sameConfirmedTurn(origin.$2, turn)) {
        throw StateError('settlement queue payload changed');
      }
    }
    for (final id in _origins.keys.toList(growable: false)) {
      if (!ids.contains(id)) {
        _origins.remove(id);
        _retiredOrigins.add(id);
      }
    }
    final peer = state.peer;
    if (peer != null) {
      for (final turn in state.queue) {
        _origins.putIfAbsent(turn.id, () => (peer, turn));
      }
    }
    _state = state;
  }

  Future<PerlicaPeerRef?> loadPeer() async => _state.peer;
  Future<List<PerlicaConfirmedTurn>> loadQueue() async => _state.queue;

  Future<void> savePeer(PerlicaPeerRef peer) => saveState(
    PerlicaSyncPrivateState(
      peer,
      _state.peer?.sameBinding(peer) == true ? _state.queue : const [],
    ),
  );

  Future<void> clearPeer() => saveState(PerlicaSyncPrivateState(null, const []));

  Future<void> saveQueue(List<PerlicaConfirmedTurn> queue) =>
      saveState(PerlicaSyncPrivateState(_state.peer, queue));

  @override
  bool supportsSettlement(PerlicaSettlementScope targetScope, String targetDeployment) =>
      scope == targetScope && deploymentRef == targetDeployment;

  @override
  bool hasSettlementProvenance(PerlicaPeerRef peer, PerlicaConfirmedTurn turn) {
    final origin = _origins[turn.id];
    return origin != null && _samePeer(origin.$1, peer) &&
        _sameConfirmedTurn(origin.$2, turn) && _samePeer(_state.peer, peer) &&
        _state.queue.any((queued) => _sameConfirmedTurn(queued, turn));
  }

  @override
  bool isSettlementTerminal(String id) => _terminalIds.contains(id);

  @override
  int? settlementRefreshFloor(PerlicaPeerRef peer) => _refreshFloors[_peerKey(peer)];

  @override
  Future<void> commitSettlement({
    required PerlicaSyncPrivateState expected,
    required PerlicaSyncPrivateState next,
    required String pendingId,
    required int terminalTimelineVersion,
    required bool Function() stillCurrent,
    required void Function() committed,
  }) async {
    final peer = expected.peer;
    if (peer == null || !isPerlicaSyncInteger(terminalTimelineVersion) ||
        expected.queue.length != 1 || expected.queue.single.id != pendingId ||
        next.queue.isNotEmpty || !_samePeer(expected.peer, next.peer) ||
        _terminalIds.contains(pendingId) || !_samePrivateState(_state, expected) ||
        !hasSettlementProvenance(peer, expected.queue.single) ||
        !stillCurrent()) return;
    _terminalIds.add(pendingId);
    final key = _peerKey(peer);
    final floor = _refreshFloors[key];
    if (floor == null || terminalTimelineVersion > floor) {
      _refreshFloors[key] = terminalTimelineVersion;
    }
    _state = next;
    _origins.remove(pendingId);
    committed();
  }
}

bool _samePrivateState(PerlicaSyncPrivateState a, PerlicaSyncPrivateState b) {
  if (!_samePeer(a.peer, b.peer) || a.queue.length != b.queue.length) return false;
  for (var i = 0; i < a.queue.length; i++) {
    if (!_sameConfirmedTurn(a.queue[i], b.queue[i])) return false;
  }
  return true;
}

bool _sameConfirmedTurn(PerlicaConfirmedTurn a, PerlicaConfirmedTurn b) =>
    a.id == b.id && a.user == b.user &&
    a.observedTimelineVersion == b.observedTimelineVersion;

bool _samePeer(PerlicaPeerRef? a, PerlicaPeerRef? b) {
  if (a == null || b == null) return a == null && b == null;
  return a.address == b.address && a.identityRef == b.identityRef &&
      a.deviceId == b.deviceId && a.generation == b.generation;
}

(String, String, String, int) _peerKey(PerlicaPeerRef peer) =>
    (peer.address, peer.identityRef, peer.deviceId, peer.generation);
