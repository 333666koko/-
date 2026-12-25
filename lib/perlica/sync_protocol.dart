// SPDX-License-Identifier: GPL-3.0-only
import 'sync_models.dart';

/// Injectable narrow protocol boundary. Implementations authenticate the host
/// before constructing a reply. R1 has no production transport.
abstract interface class PerlicaSyncProtocol {
  Future<PerlicaSyncReply> exchange(PerlicaSyncRequest request);
}

/// Local private storage boundary. Implementations must use app-private storage
/// and keep secrets out of this interface. Loads and saves are atomic across
/// the peer binding and its queue: never attach old text to a different peer
/// after a crash or interrupted binding change. Sessions using the *same store
/// object* in one Dart isolate share a publication fence; a stale session must
/// not overwrite a newer snapshot. This does not make the store API itself
/// transactional across different objects, isolates, native processes, or
/// direct callers. Production storage still needs its own ownership contract.
abstract interface class PerlicaSyncPrivateStore {
  Future<PerlicaSyncPrivateState> loadState();
  Future<void> saveState(PerlicaSyncPrivateState state);
}

class PerlicaSyncPrivateState {
  PerlicaSyncPrivateState(this.peer, Iterable<PerlicaConfirmedTurn> queue)
    : queue = List.unmodifiable(queue) {
    if (peer == null && this.queue.isNotEmpty) {
      throw ArgumentError('a queue requires a peer binding');
    }
  }

  final PerlicaPeerRef? peer;
  final List<PerlicaConfirmedTurn> queue;
}

/// Memory-only implementation for tests/prototype previews; no disk I/O.
class MemoryPerlicaSyncPrivateStore implements PerlicaSyncPrivateStore {
  PerlicaSyncPrivateState _state = PerlicaSyncPrivateState(null, const []);

  @override
  Future<PerlicaSyncPrivateState> loadState() async => _state;

  @override
  Future<void> saveState(PerlicaSyncPrivateState state) async => _state = state;

  // Convenience methods for in-memory fixture setup and inspection.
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
}
