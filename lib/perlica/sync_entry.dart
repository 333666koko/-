// SPDX-License-Identifier: GPL-3.0-only
import 'package:flutter/foundation.dart';
import 'package:luna/perlica/sync_models.dart';
import 'package:luna/perlica/sync_session.dart';

/// Explicit owner for the opt-in R1 Home entry.
///
/// The owner is supplied by a trusted upstream test/host. It contains no
/// credentials and creates no transport. A null owner keeps LunaHomePage's
/// existing legacy Perlica route unchanged; a non-null owner always selects
/// the dedicated sync route, even when its session is unpaired, expired or
/// revoked. This prevents an invalid R1 selection from silently falling back
/// to the temporary legacy bridge.
final class PerlicaSyncEntryOwner extends ChangeNotifier {
  PerlicaSyncEntryOwner(this.session);

  final PerlicaSyncSession session;
  var _revision = 0;
  var _closed = false;
  bool _revoked = false;
  Object? _lastError;
  Future<void>? _clearFuture;
  bool _clearConfirmed = false;

  int get revision => _revision;
  bool get closed => _closed;
  bool get revoked => _revoked || session.snapshot.status == PerlicaSyncStatus.revoked;
  Object? get lastError => _lastError;
  bool get clearConfirmed => _clearConfirmed;
  bool get mayOpenRoute => !_closed && !revoked;

  /// Explicit cold-start recovery. It only restores the opaque local binding
  /// and uncertain IDs; it does not read the host or produce a reply.
  Future<void> restore() async {
    if (_closed) throw StateError('Perlica sync entry owner is closed');
    if (revoked) throw StateError('Perlica sync entry owner is revoked');
    await session.restorePeerReference();
    if (_closed || revoked) return;
    _revision++;
    notifyListeners();
  }

  /// Clear the selected binding locally. The session enters revoked state
  /// immediately and any active Home route is removed by its owner listener.
  /// This is not a claim that a remote computer registry was changed.
  Future<void> clearBinding() {
    if (_closed) throw StateError('Perlica sync entry owner is closed');
    final existing = _clearFuture;
    if (existing != null) return existing;
    if (revoked) {
      return Future<void>.error(StateError('revocation already occurred; no new request'));
    }
    // Set the UI fence synchronously before the asynchronous store mutation.
    _revoked = true;
    _revision++;
    final future = session.revoke();
    _clearFuture = future.then<void>((_) {
      _lastError = null;
      _clearConfirmed = true;
      if (!_closed) notifyListeners();
    }, onError: (Object error, StackTrace stack) {
      _lastError = error;
      if (!_closed) notifyListeners();
      Error.throwWithStackTrace(error, stack);
    });
    notifyListeners();
    return _clearFuture!;
  }

  /// Parent-owned invalidation for a binding switch or explicit context cut.
  /// It preserves the opaque reference but hides cached bodies and never
  /// retries an outstanding append.
  void invalidate() {
    if (!mayOpenRoute) return;
    _revision++;
    session.disconnect();
    notifyListeners();
  }

  @override
  void dispose() {
    if (!_closed) {
      _closed = true;
      _revision++;
      session.disconnect();
    }
    super.dispose();
  }
}
