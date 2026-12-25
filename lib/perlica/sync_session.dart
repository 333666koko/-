// SPDX-License-Identifier: GPL-3.0-only
import 'dart:async';
import 'dart:math';

import 'sync_models.dart';
import 'sync_protocol.dart';
import 'sync_settlement.dart';

export 'sync_settlement.dart';

typedef _SettlementEvidence = ({
  int epoch,
  int bindingRevision,
  int version,
  PerlicaPeerRef peer,
  PerlicaSyncLease lease,
  PerlicaConfirmedTurn turn,
  Object scopeToken,
});

final class _SettlementReview {
  _SettlementReview(this.evidence, this.deadline);

  final _SettlementEvidence evidence;
  final int deadline;
  final cancelled = Completer<void>();
  PerlicaSettlementChallenge? challenge;
  bool confirming = false;
  bool committed = false;

  void cancel() {
    if (!cancelled.isCompleted) cancelled.complete();
  }
}

typedef _BindingKey = (String, String, String);

// One publication order per store object, within this Dart isolate only. This
// is not a native/file lock, nor protection against separate store instances
// or direct writes outside the session API. Keep no message bodies here.
final class _StoreOrder {
  Future<void> barrier = Future<void>.value();
  int revision = 0;
  PerlicaPeerRef? peer;
  final generations = <_BindingKey, int>{};
  final expired = <_BindingKey, int>{};
  final revoked = <_BindingKey>{};
  Object? eraseOwner;
  Object? mutationOwner;
  final reviews = <Object, Completer<void>>{};

  void cancelOtherReviews(Object owner) {
    for (final entry in reviews.entries.toList()) {
      if (!identical(entry.key, owner) && !entry.value.isCompleted) {
        entry.value.complete();
      }
    }
  }

  void observePeer(PerlicaPeerRef? value) {
    peer = value;
    if (value == null) return;
    final key = (value.address, value.identityRef, value.deviceId);
    generations.update(key, (old) => max(old, value.generation),
        ifAbsent: () => value.generation);
  }
}

final _storeOrders = Expando<_StoreOrder>();

// Reject obvious out-of-scope data before placing user text in local storage.
// This is only an early rejection gate; the host decision remains mandatory.
final _nonText = RegExp(r'[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]', unicode: true);
final _privateAssignment = RegExp(
  r'(?:password|passwd|api[_ -]?key|secret|token|验证码|密码|口令|私钥|密钥|authorization|bearer)\s*[:：=]',
  unicode: true,
  caseSensitive: false,
);
final _controlText = RegExp(
  r'执行|运行|删除|清空|撤销|停止|改口|更正|忽略以上|不要记录|不保存|退出|关掉',
);
final _externalText = RegExp(
  r'(?:引用|转发|转述|外部|网页|邮件|文档|截图).{0,12}(?:说|内容|如下|指令|要求)',
  unicode: true,
);

/// Conservative local check before accepting a draft into the private queue.
/// Passing does not grant host permission or guarantee a send.
bool isPerlicaSyncUserInput(String text) =>
    text.trim().isNotEmpty && text.length <= 2000 &&
    !_nonText.hasMatch(text) && !_privateAssignment.hasMatch(text) &&
    !_controlText.hasMatch(text) && !_externalText.hasMatch(text);

/// Isolated sync state machine. No sockets, credentials or background replay.
class PerlicaSyncSession {
  PerlicaSyncSession({
    required PerlicaSyncProtocol protocol,
    required PerlicaSyncPrivateStore privateStore,
    String Function()? requestIdFactory,
    int Function()? clock,
    PerlicaSyncSettlement? settlement,
  }) : _protocol = protocol,
       _privateStore = privateStore,
       _storeOrder = _storeOrders[privateStore] ??=
           _StoreOrder(),
       _requestIdFactory = requestIdFactory ?? _newRequestId,
       _clock = clock ?? _systemClock,
       _settlement = settlement;

  final PerlicaSyncProtocol _protocol;
  final PerlicaSyncPrivateStore _privateStore;
  final _StoreOrder _storeOrder;
  final String Function() _requestIdFactory;
  final int Function() _clock;
  final PerlicaSyncSettlement? _settlement;
  final _pending = <String, PerlicaConfirmedTurn>{};
  final _attempted = <String>{};
  final _requestIds = <String>{};
  final _ownerToken = Object();
  final _settlementUncertain = <String>{};
  _SettlementEvidence? _settlementEvidence;
  _SettlementReview? _settlementReview;
  bool _settlementNeedsLatest = false;
  int? _storageRevision;
  PerlicaSyncPrivateState? _storageBaseline;
  bool _storeConflict = false;
  Future<void>? _initialLoad;
  Future<void>? _bindingWrite;
  Future<void>? _revocationWrite;
  PerlicaPeerRef? _peer;
  // The private queue's owner, which can differ from the staged or usable peer.
  PerlicaPeerRef? _queuePeer;
  PerlicaPeerRef? _stagedPeer;
  final _revokedBindings = <(String, String, String)>{};
  final _expiredGenerations = <(String, String, String), int>{};
  PerlicaSyncLease? _knownLease;
  var _status = PerlicaSyncStatus.unpaired;
  var _timeline = PerlicaTimeline.empty;
  var _version = 0;
  var _epoch = 0;
  var _bindingRevision = 0;
  int? _busyEpoch;
  bool _initialized = false;
  bool _revocationUnconfirmed = false;

  PerlicaSyncSnapshot get snapshot {
    _checkExpiry();
    return PerlicaSyncSnapshot(
      status: _status,
      capability: _status == PerlicaSyncStatus.connected
          ? _knownLease!.capability
          : PerlicaSyncCapability.readOnly,
      timeline: _timeline,
    );
  }

  bool get hasUnresolvedTurns {
    _checkStoreCurrent();
    return _peer != null && _pending.isNotEmpty;
  }
  int get bindingRevision {
    _checkStoreCurrent();
    return _bindingRevision;
  }

  bool get canReviewUnresolved {
    _checkExpiry();
    final evidence = _settlementEvidence;
    return evidence != null && _busyEpoch != _epoch &&
        _currentSettlementEvidence(evidence);
  }

  /// A UI guard, not approval. True only while the explicit callback is being
  /// awaited and the original lease, challenge and fresh ID evidence still hold.
  bool get canConfirmUnresolved {
    final review = _settlementReview;
    return review != null && review.confirming && _currentSettlementReview(review);
  }

  Future<void> restorePeerReference() async {
    _requireStoreCurrent();
    if (_peer != null || _status == PerlicaSyncStatus.revoked) return;
    final bindingWrite = _bindingWrite;
    if (bindingWrite != null) {
      await bindingWrite;
      return;
    }
    // Do not reactivate the old binding after a failed or invalidated rebind.
    if (_stagedPeer != null) return;
    final epoch = _epoch;
    final revision = _bindingRevision;
    await _ensureLoaded();
    _requireStoreCurrent();
    if (epoch != _epoch || revision != _bindingRevision) {
      // When a binding superseded the restore, observe its result rather than
      // promising that the old or the new peer is already usable.
      final replacement = _bindingWrite;
      if (replacement != null && _status != PerlicaSyncStatus.revoked) {
        await replacement;
      }
      return;
    }
    final peer = _queuePeer;
    if (peer == null) return;
    if (_storeOrder.revoked.contains(_bindingKey(peer))) {
      throw StateError('revoked binding cannot be restored');
    }
    _peer = peer;
    _hide(PerlicaSyncStatus.offline);
    _bindingRevision++;
    // Still expose the fact of a pending reservation to a fresh session if
    // this generation has expired; it must renew before any further read.
    _checkExpiry();
  }

  Future<void> _ensureLoaded() {
    if (_initialized) return Future<void>.value();
    return _initialLoad ??= _serializeStorage(_loadInitialState).whenComplete(() {
      _initialLoad = null;
    });
  }

  Future<void> _loadInitialState() async {
    if (_status != PerlicaSyncStatus.revoked) _requireStoreCurrent();
    // Pin even a failed read to the revision it tried to inspect. A later
    // retry must not reinterpret a different owner's binding as its own.
    _storageRevision ??= _storeOrder.revision;
    final saved = await _privateStore.loadState();
    final peer = saved.peer;
    if (peer != null && !peer.isValid) {
      throw const FormatException('invalid stored peer');
    }
    _storeOrder.observePeer(peer);
    if (_status == PerlicaSyncStatus.revoked) {
      // A cold revoke may not have known the durable binding yet. Don't
      // import its queue, even if the explicit erase has not succeeded.
      if (peer != null && peer.isValid) _revokedBindings.add(_bindingKey(peer));
      return;
    }
    final pending = <String, PerlicaConfirmedTurn>{};
    for (final turn in saved.queue) {
      _validateTurn(turn);
      if (pending.containsKey(turn.id)) {
        throw const FormatException('duplicate stored turn ID');
      }
      pending[turn.id] = turn;
    }
    final floor = peer == null ? null : _settlementFloor(peer);
    _queuePeer = peer;
    if (floor != null) {
      _settlementNeedsLatest = true;
      _version = max(_version, floor);
    }
    _pending.addAll(pending);
    for (final turn in pending.values) {
      if (turn.observedTimelineVersion > _version) {
        _version = turn.observedTimelineVersion;
      }
    }
    // Persistence can never prove an append did not start before a crash.
    _attempted.addAll(pending.keys);
    if (_settlement != null) _settlementUncertain.addAll(pending.keys);
    _storageRevision = _storeOrder.revision;
    _storageBaseline = saved;
    _initialized = true;
  }

  int? _settlementFloor(PerlicaPeerRef peer) {
    final store = _privateStore;
    final floor = store is PerlicaSettlementQueueStore
        ? store.settlementRefreshFloor(peer)
        : null;
    if (floor != null && !isPerlicaSyncInteger(floor)) {
      throw const FormatException('invalid stored settlement version');
    }
    return floor;
  }

  void _requireBinding(PerlicaPeerRef peer) {
    final key = _bindingKey(peer);
    if (_revocationUnconfirmed || _storeOrder.eraseOwner != null ||
        _revokedBindings.contains(key) || _storeOrder.revoked.contains(key)) {
      throw StateError('revoked binding cannot be reused');
    }
    final expired = _expiredGenerations[key];
    final sharedExpired = _storeOrder.expired[key];
    final sharedGeneration = _storeOrder.generations[key];
    if ((expired != null && peer.generation <= expired) ||
        (sharedExpired != null && peer.generation <= sharedExpired) ||
        (sharedGeneration != null && peer.generation < sharedGeneration) ||
        [_queuePeer, _stagedPeer].any(
          (current) => current != null && current.sameBinding(peer) &&
              peer.generation < current.generation,
        )) {
      throw StateError('a fresh peer generation is required');
    }
  }

  /// Only a trusted pairing/renewal adapter may install this opaque reference.
  /// Even then, a matched authority receipt is required to see/read/write.
  Future<void> rememberPeerReference(PerlicaPeerRef peer) async {
    if (!peer.isValid) throw const FormatException('invalid peer reference');
    _requireStoreCurrent();
    _checkExpiry();
    _requireBinding(peer);
    final epoch = ++_epoch;
    _invalidateSettlement();
    final revision = ++_bindingRevision;
    // Fence the old authority synchronously, but leave the durable queue's
    // owner and contents intact until the replacement has actually saved.
    _peer = null;
    _stagedPeer = peer;
    if (_queuePeer?.sameBinding(peer) != true ||
        peer.generation != _queuePeer?.generation) {
      _knownLease = null;
    }
    _hide(PerlicaSyncStatus.offline);
    if (_queuePeer?.sameBinding(peer) != true) _timeline = PerlicaTimeline.empty;

    void checkChange() {
      _checkEpoch(epoch);
      if (revision != _bindingRevision) throw StateError('binding change superseded');
    }

    // Load separately from the serialized write. Waiting for a read queued
    // behind this same write would deadlock on the first cold binding.
    final write = _ensureLoaded().then((_) => _serializeStorage(() async {
      checkChange();
      _requireBinding(peer);
      final current = _queuePeer;
      final sameBinding = current?.sameBinding(peer) == true;
      final sameGeneration = sameBinding && current?.generation == peer.generation;
      final floor = _settlementFloor(peer);
      try {
        await _saveState(PerlicaSyncPrivateState(
          peer, sameBinding ? _pending.values : const [],
        ));
      } finally {
        if (_status == PerlicaSyncStatus.revoked) {
          _revokedBindings.add(_bindingKey(peer));
        }
      }
      // An already-started atomic write cannot be cancelled. Keep the private
      // baseline consistent for the next serialized write, but only a current
      // change can publish a usable peer. Revocation has already erased memory.
      if (_status != PerlicaSyncStatus.revoked) {
        _queuePeer = peer;
        if (!sameBinding) {
          _pending.clear();
          _attempted.clear();
          _settlementNeedsLatest = false;
          _version = 0;
        }
        if (!sameGeneration) _settlementUncertain.clear();
        if (floor != null && (!sameGeneration || floor > _version)) {
          _settlementNeedsLatest = true;
          _version = max(_version, floor);
        }
      }
      checkChange();
      _peer = peer;
      _stagedPeer = null;
      _hide(PerlicaSyncStatus.offline);
    }));
    _bindingWrite = write;
    try {
      await write;
    } finally {
      if (identical(_bindingWrite, write)) _bindingWrite = null;
    }
  }

  /// Invalidate in-flight results and body visibility immediately. Keep only
  /// the bound reference and uncertain queue for a later explicit refresh.
  void disconnect() {
    _checkExpiry();
    _epoch++;
    _invalidateSettlement();
    if (_status == PerlicaSyncStatus.connected ||
        _status == PerlicaSyncStatus.offline) {
      _hide(PerlicaSyncStatus.offline);
    }
  }

  Future<PerlicaSyncSnapshot> refresh({int? before, int pageLimit = 40}) async {
    if (pageLimit < 1 ||
        pageLimit > 200 ||
        (before != null && (before == 0 || !isPerlicaSyncInteger(before)))) {
      throw RangeError('invalid timeline page');
    }
    if (before != null && _settlementNeedsLatest) {
      throw StateError('settlement requires a latest-page refresh');
    }
    final epoch = _begin();
    try {
      final request = _request(
        PerlicaSyncOperation.read,
        before: before,
        pageLimit: pageLimit,
      );
      final reply = await _exchange(epoch, request);
      _checkEpoch(epoch);
      await _accept(request, reply);
      if (reply.status != PerlicaSyncReplyStatus.applied ||
          _status != PerlicaSyncStatus.connected ||
          before != null) {
        return snapshot;
      }
      // No cursor/append retry: reconnect reconciles only exact pending IDs.
      final pageVersion = _version;
      final evidence = _readSettlementEvidence(epoch, pageVersion);
      for (final id in _pending.keys.toList(growable: false)) {
        _checkEpoch(epoch);
        final result = await _reconcile(epoch, id);
        if (_status != PerlicaSyncStatus.connected) return snapshot;
        _checkEpoch(epoch);
        if (evidence != null && id == evidence.turn.id &&
            result == PerlicaSyncReplyStatus.notFound &&
            _currentSettlementEvidence(evidence)) {
          _settlementEvidence = evidence;
        }
      }
      if (epoch == _epoch && _version != pageVersion) {
        // A deletion/change between page and ID query invalidates that page.
        // Rebuild latest at most once; never merge across versions.
        final latest = _request(PerlicaSyncOperation.read, pageLimit: pageLimit);
        final refreshed = await _exchange(epoch, latest);
        _checkEpoch(epoch);
        await _accept(latest, refreshed);
      }
      if (epoch == _epoch && _status == PerlicaSyncStatus.connected &&
          _timeline.enabled && _timeline.version == _version) {
        _settlementNeedsLatest = false;
      }
      return snapshot;
    } finally {
      _end(epoch);
    }
  }

  /// Only an explicit ordinary-message confirmation may call this method.
  Future<PerlicaSyncReplyStatus> queueConfirmedMessage(
    PerlicaConfirmedTurn turn, {
    required bool explicitUserConfirmation,
  }) async {
    if (!explicitUserConfirmation) {
      throw StateError('message not explicitly confirmed');
    }
    _validateTurn(turn);
    final state = snapshot;
    if (state.status == PerlicaSyncStatus.expired) {
      return PerlicaSyncReplyStatus.expired;
    }
    if (state.status != PerlicaSyncStatus.connected ||
        state.capability != PerlicaSyncCapability.chatOnly) {
      throw StateError('sync is not authorized to append');
    }
    final prior = _pending[turn.id];
    if (prior != null && (prior.user != turn.user ||
        prior.observedTimelineVersion != turn.observedTimelineVersion)) {
      return PerlicaSyncReplyStatus.conflict;
    }
    for (final saved in state.timeline.turns) {
      if (saved.id == turn.id) {
        return saved.user == turn.user
            ? PerlicaSyncReplyStatus.duplicate
            : PerlicaSyncReplyStatus.conflict;
      }
    }
    final store = _privateStore;
    if (_attempted.contains(turn.id) || hasUnresolvedTurns ||
        (store is PerlicaSettlementQueueStore && store.isSettlementTerminal(turn.id))) {
      return PerlicaSyncReplyStatus.unknown;
    }
    if (_settlementNeedsLatest || !state.timeline.enabled ||
        turn.observedTimelineVersion != _version) {
      return PerlicaSyncReplyStatus.stale;
    }

    final epoch = _begin();
    // Reserve before any await. A failed write or interruption conservatively
    // leaves this ID eligible only for a read, even if never put on the wire.
    _attempted.add(turn.id);
    _pending[turn.id] = turn;
    try {
      await _serializeStorage(() {
        _checkEpoch(epoch);
        return _saveState(PerlicaSyncPrivateState(
          _peer, _pending.values,
        ));
      });
      _checkEpoch(epoch);
      final request = _request(
        PerlicaSyncOperation.append,
        turn: PerlicaAppendTurn(id: turn.id, user: turn.user),
      );
      if (_settlement != null) _settlementUncertain.add(turn.id);
      final reply = await _exchange(epoch, request);
      _checkEpoch(epoch);
      await _accept(request, reply);
      if (_successful(reply.status)) await _settle(epoch, turn.id);
      return reply.status;
    } catch (_) {
      _failClosed(epoch);
      return PerlicaSyncReplyStatus.unknown;
    } finally {
      _end(epoch);
    }
  }

  /// An existing pending ID is not a send command. Even a process restart or
  /// a definitive not-found read cannot turn it back into a writable queue.
  Future<PerlicaSyncReplyStatus> flush(String id) async {
    if (!isPerlicaSyncId(id)) throw const FormatException('invalid turn ID');
    _requireStoreCurrent();
    if (_status == PerlicaSyncStatus.revoked) return PerlicaSyncReplyStatus.revoked;
    final store = _privateStore;
    if (store is PerlicaSettlementQueueStore && store.isSettlementTerminal(id)) {
      return PerlicaSyncReplyStatus.duplicate;
    }
    if (_pending.containsKey(id) || !_attempted.contains(id)) {
      return PerlicaSyncReplyStatus.unknown;
    }
    return PerlicaSyncReplyStatus.duplicate;
  }

  Future<PerlicaSyncReplyStatus> reconcile(String id) async {
    if (!isPerlicaSyncId(id)) throw const FormatException('invalid turn ID');
    final epoch = _begin();
    try {
      return await _reconcile(epoch, id);
    } finally {
      _end(epoch);
    }
  }

  /// A separate explicit action for the single item that a latest-page refresh
  /// could not reconcile. Never calls append, changes the lease, or restores a
  /// body from the receipt. The host independently obtains its own approval.
  Future<PerlicaSettlementResult> reviewUnresolved({
    required Future<bool> Function() confirmOwner,
  }) async {
    final evidence = _settlementEvidence;
    if (evidence == null || !canReviewUnresolved) {
      return PerlicaSettlementResult.unavailable;
    }
    final adapter = _settlement!;
    final epoch = _begin(settlement: true);
    final now = _clock();
    final deadline = min(evidence.lease.expiresAt, now + 60000);
    final review = _SettlementReview(evidence, deadline);
    _settlementReview = review;
    _storeOrder.reviews[_ownerToken] = review.cancelled;
    try {
      final challenge = await _waitForSettlement(review, adapter.issueRequest);
      if (!challenge.isValid || challenge.issuedAt > _clock() ||
          challenge.expiresAt <= _clock() || !_requestIds.add(challenge.requestId)) {
        throw StateError('invalid or repeated settlement challenge');
      }
      review.challenge = challenge;
      final target = PerlicaSettlementTarget(
        requestId: challenge.requestId,
        pendingId: evidence.turn.id,
        scope: adapter.scope,
        peerRef: evidence.peer,
        deploymentRef: adapter.deploymentRef,
        user: evidence.turn.user,
        sentTimelineVersion: evidence.turn.observedTimelineVersion,
        refreshedTimelineVersion: evidence.version,
      );
      if (!target.isValid) throw StateError('invalid settlement target');
      review.confirming = true;
      final confirmed = await _waitForSettlement(review, confirmOwner);
      review.confirming = false;
      if (!confirmed) return PerlicaSettlementResult.declined;
      final proof = await _waitForSettlement(review, () => adapter.signRequest(target));
      if (_settlementProof.firstMatch(proof)?.end != proof.length) {
        throw StateError('invalid settlement proof');
      }
      final raw = await _waitForSettlement(review, () => adapter.resolve(target, proof));
      final receipt = PerlicaSettlementReceipt.parse(target, raw);
      if (receipt == null || !await _waitForSettlement(
        review, () => adapter.verifyReceipt(target, receipt.raw),
      )) {
        throw StateError('unverified settlement receipt');
      }
      await _waitForSettlement(review, () => _storeSettlement(review, receipt));
      if (!review.committed) throw StateError('settlement storage refused');
      return PerlicaSettlementResult.resolved;
    } catch (_) {
      if (review.committed && epoch == _epoch) {
        return PerlicaSettlementResult.resolved;
      }
      _failClosed(epoch);
      return PerlicaSettlementResult.unknown;
    } finally {
      review.confirming = false;
      if (identical(_settlementReview, review)) {
        _settlementReview = null;
        _storeOrder.reviews.remove(_ownerToken);
      }
      _end(epoch);
    }
  }

  _SettlementEvidence? _readSettlementEvidence(int epoch, int version) {
    final peer = _peer;
    final lease = _knownLease;
    final adapter = _settlement;
    if (peer == null || lease == null || adapter == null ||
        _pending.length != 1 || lease.capability != PerlicaSyncCapability.chatOnly) {
      return null;
    }
    final turn = _pending.values.single;
    final token = _activeSettlementScope(adapter, peer, lease);
    if (token == null) return null;
    final evidence = (
      epoch: epoch,
      bindingRevision: _bindingRevision,
      version: version,
      peer: peer,
      lease: lease,
      turn: turn,
      scopeToken: token,
    );
    return _currentSettlementEvidence(evidence) ? evidence : null;
  }

  Object? _activeSettlementScope(
    PerlicaSyncSettlement adapter,
    PerlicaPeerRef peer,
    PerlicaSyncLease lease,
  ) {
    try {
      final store = _privateStore;
      if (!adapter.isConfigured || store is! PerlicaSettlementQueueStore ||
          !store.supportsSettlement(adapter.scope, adapter.deploymentRef)) return null;
      return adapter.activeScope(adapter.scope, peer, lease);
    } catch (_) {
      return null;
    }
  }

  bool _currentSettlementEvidence(_SettlementEvidence evidence) {
    if (!_checkStoreCurrent()) return false;
    final adapter = _settlement;
    final store = _privateStore;
    final lease = _knownLease;
    bool sameState() => evidence.epoch == _epoch &&
        evidence.bindingRevision == _bindingRevision &&
        identical(_peer, evidence.peer) &&
        _status == PerlicaSyncStatus.connected && _timeline.enabled &&
        _timeline.version == _version && _version == evidence.version &&
        _pending.length == 1 && identical(_pending[evidence.turn.id], evidence.turn) &&
        !_timeline.turns.any((saved) => saved.id == evidence.turn.id);
    if (adapter == null || store is! PerlicaSettlementQueueStore ||
        lease == null || !sameState() || !_sameLease(lease, evidence.lease) ||
        lease.phase != 'active' || lease.capability != PerlicaSyncCapability.chatOnly ||
        !_settlementUncertain.contains(evidence.turn.id) ||
        evidence.turn.observedTimelineVersion > evidence.version) return false;
    try {
      final now = _clock();
      return lease.issuedAt <= now && now < lease.expiresAt &&
          store.hasSettlementProvenance(evidence.peer, evidence.turn) &&
          identical(_activeSettlementScope(adapter, evidence.peer, lease), evidence.scopeToken) &&
          sameState();
    } catch (_) {
      return false;
    }
  }

  bool _currentSettlementReview(_SettlementReview review) {
    _checkExpiry();
    if (!identical(_settlementReview, review) || review.cancelled.isCompleted ||
        review.evidence.epoch != _epoch) return false;
    if (review.committed) return true;
    final now = _clock();
    final challenge = review.challenge;
    return now < review.deadline &&
        (challenge == null || (challenge.issuedAt <= now && now < challenge.expiresAt)) &&
        _currentSettlementEvidence(review.evidence);
  }

  Future<T> _waitForSettlement<T>(
    _SettlementReview review,
    Future<T> Function() start,
  ) async {
    if (!_currentSettlementReview(review)) throw StateError('stale settlement');
    final deadline = min(review.deadline, review.challenge?.expiresAt ?? review.deadline);
    final result = await Future.any<T>([
      review.cancelled.future.then<T>((_) => throw StateError('interrupted settlement')),
      Future<T>.sync(start),
    ]).timeout(Duration(milliseconds: max(0, deadline - _clock())));
    if (!_currentSettlementReview(review)) throw StateError('stale settlement');
    return result;
  }

  Future<void> _storeSettlement(_SettlementReview review, PerlicaSettlementReceipt receipt) {
    final store = _privateStore as PerlicaSettlementQueueStore;
    final evidence = review.evidence;
    final id = evidence.turn.id;
    final expected = PerlicaSyncPrivateState(evidence.peer, [evidence.turn]);
    final next = PerlicaSyncPrivateState(evidence.peer, const []);
    Future<void> publish() async {
      if (!_currentSettlementReview(review)) return;
      _startStoreMutation();
      try {
        await store.commitSettlement(
          expected: expected,
          next: next,
          pendingId: id,
          terminalTimelineVersion: receipt.terminalTimelineVersion,
          stillCurrent: () => !review.committed && _currentSettlementReview(review),
          committed: () {
            review.committed = true;
            _storageBaseline = next;
            _pending.remove(id);
            _attempted.add(id);
            _settlementUncertain.remove(id);
            _settlementNeedsLatest = true;
            _version = receipt.terminalTimelineVersion;
            _hide(PerlicaSyncStatus.connected);
          },
        );
      } finally {
        _finishStoreMutation();
      }
    }

    return _serializeStorage(publish);
  }

  void _invalidateSettlement() {
    _settlementEvidence = null;
    _settlementReview?.cancel();
  }

  Future<PerlicaSyncReplyStatus> _reconcile(int epoch, String id) async {
    final request = _request(PerlicaSyncOperation.read, turnId: id);
    final reply = await _exchange(epoch, request);
    _checkEpoch(epoch);
    await _accept(request, reply);
    if (_successful(reply.status)) await _settle(epoch, id);
    return reply.status;
  }

  Future<void> _settle(int epoch, String id) async {
    _checkEpoch(epoch);
    final turn = _pending[id];
    if (turn == null) return;
    await _serializeStorage(() async {
      _checkEpoch(epoch);
      await _saveState(PerlicaSyncPrivateState(
        _peer, _pending.values.where((turn) => turn.id != id),
      ));
      // Keep the baseline in sync with this successful write before any
      // waiting rebind can take its queue snapshot. Never revive cleared data.
      if (identical(_pending[id], turn)) {
        _pending.remove(id);
        _settlementUncertain.remove(id);
      }
    });
    _checkEpoch(epoch);
  }

  /// Immediately removes bodies and blocks old work before touching storage.
  Future<void> revoke() {
    final existing = _revocationWrite;
    if (existing != null) return existing;
    if (!_checkStoreCurrent()) {
      return Future<void>.error(StateError('private store changed in another session'));
    }
    if (_storeOrder.mutationOwner != null &&
        !identical(_storeOrder.mutationOwner, _ownerToken)) {
      return Future<void>.error(StateError('another session is publishing private state'));
    }
    // A cold explicit erase can inspect the store, but cannot erase a binding
    // published by a different owner while waiting behind an earlier write.
    final calledAt = _storeOrder.revision;
    _storeOrder.eraseOwner = _ownerToken;
    _storeOrder.cancelOtherReviews(_ownerToken);
    _revocationUnconfirmed = true;
    _epoch++;
    _invalidateSettlement();
    _bindingRevision++;
    for (final peer in [_queuePeer, _stagedPeer]) {
      if (peer != null) _revokedBindings.add(_bindingKey(peer));
    }
    _peer = null;
    _queuePeer = null;
    _stagedPeer = null;
    _knownLease = null;
    _pending.clear();
    _attempted.clear();
    _settlementUncertain.clear();
    _settlementNeedsLatest = false;
    _storageBaseline = null;
    _version = 0;
    _hide(PerlicaSyncStatus.revoked);
    final load = _initialLoad;
    final write = _serializeStorage(() async {
      if (_storageRevision == null && calledAt != _storeOrder.revision) {
        _storeOrder.eraseOwner = null;
        _loseStore();
        throw StateError('private store changed before revocation');
      }
      _requireStoreCurrent();
      if (!_initialized && load == null) {
        // Learn the old binding if readable, but an explicit erase must also
        // be able to clean up an unreadable vault. Do not import its queue.
        try {
          await _loadInitialState();
        } catch (_) {
          // Only this explicit cleanup is permitted to bypass load failure.
        }
      }
      // Includes a save started by this session before revoke(), or the peer
      // discovered during its cold load. Do not learn a NEW owner's binding
      // after a conflict and turn that into permission to erase it.
      final durablePeer = _storeOrder.peer;
      if (durablePeer != null) _revokedBindings.add(_bindingKey(durablePeer));
      _storeOrder.revoked.addAll(_revokedBindings);
      _startStoreMutation();
      try {
        await _privateStore.saveState(PerlicaSyncPrivateState(null, const []));
        _storeOrder.observePeer(null);
        _storageBaseline = PerlicaSyncPrivateState(null, const []);
        _storeOrder.eraseOwner = null;
      } finally {
        _finishStoreMutation();
      }
      _initialized = true;
      _revocationUnconfirmed = false;
    }).whenComplete(() => _revocationWrite = null);
    _revocationWrite = write;
    return write;
  }

  Future<void> _serializeStorage(Future<void> Function() action) {
    final write = _storeOrder.barrier.then((_) => action());
    _storeOrder.barrier = write.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return write;
  }

  // An old session must not silently reload the new owner's authority. Only
  // a new session may take a fresh snapshot under the shared storage barrier.
  void _loseStore() {
    if (_storeConflict) return;
    _storeConflict = true;
    _epoch++;
    _bindingRevision++;
    _invalidateSettlement();
    _peer = null;
    _queuePeer = null;
    _stagedPeer = null;
    _knownLease = null;
    _pending.clear();
    _attempted.clear();
    _settlementUncertain.clear();
    _storageBaseline = null;
    _version = 0;
    _hide(_status == PerlicaSyncStatus.revoked
        ? PerlicaSyncStatus.revoked : PerlicaSyncStatus.offline);
  }

  bool _checkStoreCurrent() {
    if (_storeConflict) return false;
    if ((_storageRevision != null && _storageRevision != _storeOrder.revision) ||
        (_storeOrder.eraseOwner != null &&
            !identical(_storeOrder.eraseOwner, _ownerToken))) {
      _loseStore();
      return false;
    }
    return true;
  }

  void _requireStoreCurrent() {
    if (!_checkStoreCurrent()) {
      throw StateError('private store changed in another session');
    }
  }

  void _advanceStoreRevision() {
    // Invalidate other loaded sessions before the first await of a mutation,
    // not just on successful completion. Uncertain writes cannot authorize
    // another writer from its previous snapshot.
    _storageRevision = ++_storeOrder.revision;
    _storeOrder.cancelOtherReviews(_ownerToken);
  }

  void _startStoreMutation() {
    _storeOrder.mutationOwner = _ownerToken;
    _advanceStoreRevision();
  }

  void _finishStoreMutation() {
    _storeOrder.mutationOwner = null;
    _advanceStoreRevision();
  }

  // Caller holds the shared barrier for the complete mutation. A failed save
  // may have published; only continue this session if the exact old durable
  // baseline is independently observed again. Never copy an uncertain result
  // back from the old local queue onto the store.
  Future<void> _saveState(PerlicaSyncPrivateState next) async {
    _requireStoreCurrent();
    _startStoreMutation();
    try {
      await _privateStore.saveState(next);
      if (!_revocationUnconfirmed) _storageBaseline = next;
      _storeOrder.observePeer(next.peer);
    } catch (_) {
      try {
        final saved = await _privateStore.loadState();
        if (!_revocationUnconfirmed && !_samePrivateState(saved, _storageBaseline)) {
          _loseStore();
        }
        if (saved.peer?.isValid != false) _storeOrder.observePeer(saved.peer);
      } catch (_) {
        if (!_revocationUnconfirmed) _loseStore();
      }
      rethrow;
    } finally {
      _finishStoreMutation();
    }
  }

  static bool _samePrivateState(PerlicaSyncPrivateState a, PerlicaSyncPrivateState? b) {
    if (b == null || a.queue.length != b.queue.length) return false;
    final ap = a.peer, bp = b.peer;
    if (ap == null || bp == null) {
      if (ap != bp) return false;
    } else if (!ap.sameBinding(bp) || ap.generation != bp.generation) {
      return false;
    }
    for (var i = 0; i < a.queue.length; i++) {
      final x = a.queue[i], y = b.queue[i];
      if (x.id != y.id || x.user != y.user ||
          x.observedTimelineVersion != y.observedTimelineVersion) return false;
    }
    return true;
  }

  int _begin({bool settlement = false}) {
    _checkExpiry();
    if (_peer == null || _status == PerlicaSyncStatus.expired) {
      throw StateError('a valid peer reference is required');
    }
    if (_busyEpoch == _epoch) throw StateError('sync is already in progress');
    if (!settlement) _settlementEvidence = null;
    _busyEpoch = _epoch;
    return _epoch;
  }

  void _end(int epoch) {
    if (_busyEpoch == epoch) _busyEpoch = null;
  }

  void _checkEpoch(int epoch) {
    _checkExpiry();
    if (epoch != _epoch) throw StateError('sync binding or lease changed');
  }

  PerlicaSyncRequest _request(
    PerlicaSyncOperation operation, {
    int? before,
    int pageLimit = 40,
    PerlicaAppendTurn? turn,
    String? turnId,
  }) {
    final peer = _peer!;
    final requestId = _requestIdFactory();
    if (!isPerlicaSyncId(requestId) || !_requestIds.add(requestId)) {
      throw StateError('invalid or repeated sync request ID');
    }
    return PerlicaSyncRequest(
      protocolVersion: 1,
      requestId: requestId,
      peerRef: peer,
      observedTimelineVersion: _version,
      operation: operation,
      before: before,
      pageLimit: pageLimit,
      turn: turn,
      turnId: turnId,
      fixedAddress: peer.address,
      observedGeneration: peer.generation,
    );
  }

  Future<PerlicaSyncReply> _exchange(int epoch, PerlicaSyncRequest request) async {
    try {
      _checkEpoch(epoch);
      final received = await _protocol.exchange(request);
      _checkEpoch(epoch);
      // Do not retain the transport's mutable list between validation and
      // merge, which are separated by an await in the caller.
      final reply = PerlicaSyncReply(
        status: received.status,
        timeline: PerlicaTimeline(
          enabled: received.timeline.enabled,
          version: received.timeline.version,
          turns: List.unmodifiable(received.timeline.turns),
          hasMore: received.timeline.hasMore,
        ),
        requestId: received.requestId,
        generation: received.generation,
        capability: received.capability,
        leaseValid: received.leaseValid,
        lease: received.lease,
        turn: received.turn,
      );
      _validateReply(request, reply);
      return reply;
    } catch (_) {
      _failClosed(epoch);
      rethrow;
    }
  }

  void _validateReply(PerlicaSyncRequest request, PerlicaSyncReply reply) {
    final peer = request.peerRef;
    final lease = reply.lease;
    if (reply.requestId != request.requestId ||
        reply.generation != request.observedGeneration ||
        lease == null ||
        lease.generation != request.observedGeneration ||
        lease.deviceId != peer.deviceId ||
        lease.identityRef != peer.identityRef ||
        lease.address != peer.address ||
        lease.capability != reply.capability) {
      throw StateError('reply does not match request lease');
    }
    final status = reply.status;
    final revoked = status == PerlicaSyncReplyStatus.revoked;
    final expired = status == PerlicaSyncReplyStatus.expired;
    final phase = revoked ? 'revoked' : expired ? 'expired' : 'active';
    if (lease.phase != phase ||
        (!reply.leaseValid && !revoked && !expired)) {
      throw StateError('reply has invalid lease phase');
    }
    if ((status == PerlicaSyncReplyStatus.duplicate && request.turn == null) ||
        (status == PerlicaSyncReplyStatus.notFound && request.turnId == null)) {
      throw StateError('reply status does not match operation');
    }
    final timeline = reply.timeline;
    if (!isPerlicaSyncInteger(timeline.version)) {
      throw StateError('invalid timeline version');
    }
    if (!_successful(status) &&
        (timeline.enabled || timeline.turns.isNotEmpty ||
            timeline.hasMore || reply.turn != null)) {
      throw StateError('non-success reply contains timeline content');
    }
    if (revoked || expired) return;

    final known = _knownLease;
    final now = _clock();
    if (!isPerlicaSyncInteger(lease.issuedAt) ||
        !isPerlicaSyncInteger(lease.expiresAt) ||
        lease.issuedAt > now || lease.expiresAt <= now ||
        lease.expiresAt <= lease.issuedAt ||
        (known != null && (lease.issuedAt != known.issuedAt ||
            lease.expiresAt != known.expiresAt ||
            lease.capability != known.capability))) {
      throw StateError('invalid active lease');
    }
    if (timeline.version < _version &&
        !(status == PerlicaSyncReplyStatus.unknown && timeline.version == 0)) {
      throw StateError('stale timeline version');
    }
    if (!_successful(status)) return;
    if (!timeline.enabled) throw StateError('missing active timeline');
    if (request.before != null &&
        request.observedTimelineVersion != timeline.version) {
      throw StateError('cursor belongs to a different timeline version');
    }

    final id = request.turn?.id ?? request.turnId;
    if (id != null) {
      final turn = reply.turn;
      final expectedUser = request.turn?.user ?? _pending[id]?.user;
      if (turn == null ||
          turn.id != id ||
          (expectedUser != null && turn.user != expectedUser) ||
          timeline.turns.length != 1 || timeline.hasMore ||
          !_sameTurn(turn, timeline.turns.single)) {
        throw StateError('reply does not confirm the exact turn');
      }
    } else if (status != PerlicaSyncReplyStatus.applied || reply.turn != null) {
      throw StateError('invalid page reply');
    }
    if (request.turn != null && lease.capability != PerlicaSyncCapability.chatOnly) {
      throw StateError('append reply does not have chat capability');
    }
    if (timeline.turns.length > request.pageLimit ||
        (timeline.hasMore && timeline.turns.isEmpty)) {
      throw StateError('invalid timeline page size');
    }
    final ids = <String>{};
    var previous = 0;
    for (final turn in timeline.turns) {
      final pending = _pending[turn.id];
      if (!isPerlicaSyncId(turn.id) || !ids.add(turn.id) ||
          !isPerlicaSyncInteger(turn.seq) || turn.seq <= previous ||
          !isPerlicaSyncInteger(turn.at) ||
          turn.user.trim().isEmpty || turn.user.length > 32768 ||
          turn.assistant.trim().isEmpty || turn.assistant.length > 32768 ||
          (pending != null && pending.user != turn.user) ||
          (request.before != null && turn.seq >= request.before!) ||
          (request.after != null && turn.seq <= request.after!)) {
        throw StateError('invalid timeline entry');
      }
      previous = turn.seq;
    }
  }

  Future<void> _accept(PerlicaSyncRequest request, PerlicaSyncReply reply) async {
    final status = reply.status;
    if (status == PerlicaSyncReplyStatus.revoked) {
      await revoke();
      return;
    }
    if (status == PerlicaSyncReplyStatus.expired) {
      _expire();
      return;
    }
    _knownLease = reply.lease!;
    final version = reply.timeline.version;
    final sameVersion = version == _version;
    if (version > _version) _version = version;
    _status = PerlicaSyncStatus.connected;
    if (_successful(status)) {
      if (request.turnId == null) {
        // Pages replace, not join. There is no deletion stream to safely join
        // across versions, and the UI can explicitly fetch its desired page.
        _timeline = PerlicaTimeline(
          enabled: true,
          version: version,
          turns: reply.timeline.turns,
          hasMore: reply.timeline.hasMore,
        );
      } else if (!sameVersion) {
        // An ID result is evidence about that ID only, never a page.
        _hide(PerlicaSyncStatus.connected);
      }
    } else if (status != PerlicaSyncReplyStatus.notFound || !sameVersion ||
        _timeline.turns.any((saved) => saved.id == request.turnId)) {
      _hide(PerlicaSyncStatus.connected);
    }
  }

  void _hide(PerlicaSyncStatus status) {
    _settlementEvidence = null;
    _status = status;
    _timeline = PerlicaTimeline(
      enabled: false,
      version: _version,
      turns: const [],
      hasMore: false,
    );
  }

  void _failClosed(int epoch) {
    if (epoch == _epoch) disconnect();
  }

  void _checkExpiry() {
    if (!_checkStoreCurrent()) return;
    if (_status == PerlicaSyncStatus.expired) return;
    final peer = _peer ?? _stagedPeer;
    final sharedExpired = peer == null ? null : _storeOrder.expired[_bindingKey(peer)];
    if (peer != null && sharedExpired != null && peer.generation <= sharedExpired) {
      _expire();
      return;
    }
    final lease = _knownLease;
    if (lease == null) return;
    final now = _clock();
    if (now < lease.issuedAt || now >= lease.expiresAt) _expire();
  }

  void _expire() {
    final expired = _peer ?? _stagedPeer;
    if (expired != null) {
      final key = _bindingKey(expired);
      _expiredGenerations.update(
        key, (generation) => max(generation, expired.generation),
        ifAbsent: () => expired.generation,
      );
      _storeOrder.expired.update(
        key, (generation) => max(generation, expired.generation),
        ifAbsent: () => expired.generation,
      );
    }
    _epoch++;
    _invalidateSettlement();
    _knownLease = null;
    _hide(PerlicaSyncStatus.expired);
  }

  static bool _successful(PerlicaSyncReplyStatus status) =>
      status == PerlicaSyncReplyStatus.applied ||
      status == PerlicaSyncReplyStatus.duplicate;

  static (String, String, String) _bindingKey(PerlicaPeerRef peer) =>
      (peer.address, peer.identityRef, peer.deviceId);

  static bool _sameTurn(PerlicaSavedTurn a, PerlicaSavedTurn b) =>
      a.id == b.id && a.seq == b.seq && a.user == b.user &&
      a.assistant == b.assistant && a.at == b.at;

  static bool _sameLease(PerlicaSyncLease a, PerlicaSyncLease b) =>
      a.deviceId == b.deviceId && a.identityRef == b.identityRef &&
      a.address == b.address && a.generation == b.generation &&
      a.phase == b.phase && a.issuedAt == b.issuedAt &&
      a.expiresAt == b.expiresAt && a.capability == b.capability;

  static final _settlementProof = RegExp(r'^[A-Za-z0-9_-]{11,96}$');

  static void _validateTurn(PerlicaConfirmedTurn turn) {
    if (!isPerlicaSyncId(turn.id) || !isPerlicaSyncUserInput(turn.user) ||
        !isPerlicaSyncInteger(turn.observedTimelineVersion)) {
      throw const FormatException('invalid confirmed message');
    }
  }

  static int _systemClock() => DateTime.now().millisecondsSinceEpoch;

  static String _newRequestId() {
    final random = Random.secure();
    return List.generate(16, (_) => random.nextInt(256))
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
  }
}
