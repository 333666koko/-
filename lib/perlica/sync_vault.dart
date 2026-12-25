// SPDX-License-Identifier: GPL-3.0-only
import 'package:flutter/services.dart';

import 'sync_models.dart';
import 'sync_protocol.dart';
import 'sync_session.dart' show isPerlicaSyncUserInput;

/// R1 candidate only. No default instance, UI, automatic opening, transport,
/// credentials or live device access. Use one owner after separate, informed
/// user consent for *synthetic* test data. The caller must establish provenance:
/// flags and regular expressions cannot prove that arbitrary text is nonprivate.
/// The queue means "explicitly requested send, outcome unknown", including a
/// crash between reservation and actual exchange. It must never be replayed.
/// Closing releases access, not stored data; revocation erases both key and file.
/// Reopen requires fresh consent. Android's app-private key and authenticated
/// encryption do not establish authority or protect against privileged rollback.
final class AndroidPerlicaSyncPrivateStore implements PerlicaSyncPrivateStore {
  AndroidPerlicaSyncPrivateStore._();

  static const _channel = MethodChannel('com.luna.luna/perlica_sync_vault');
  static const maxPendingTurns = 32;
  static const _format = 1;
  static final _sensitive = RegExp(
    r'password|passwd|api[_ -]?key|secret|token|验证码|密码|口令|私钥|密钥|'
    r'authorization|bearer|credential|身份证|银行卡|手机号|住址|私密|隐私',
    caseSensitive: false,
  );

  bool _closed = false;
  bool _failed = false;
  Future<void> _barrier = Future<void>.value();

  static Future<AndroidPerlicaSyncPrivateStore> open({
    required bool exactConsent,
    required bool syntheticOnly,
  }) async {
    if (!exactConsent || !syntheticOnly) {
      throw StateError('explicit synthetic test consent required');
    }
    _ack(await _channel.invokeMethod<Object?>('open', {
      'exactConsent': true,
      'syntheticOnly': true,
    }));
    return AndroidPerlicaSyncPrivateStore._();
  }

  Future<T> _serial<T>(Future<T> Function() action) {
    final result = _barrier.then((_) => action());
    _barrier = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  void _requireOpen({bool cleanup = false}) {
    if (_closed || (_failed && !cleanup)) {
      throw StateError('sync vault unavailable');
    }
  }

  Future<T> _storage<T>(Future<T> Function() action) async {
    try {
      return await action();
    } catch (_) {
      _failed = true;
      rethrow;
    }
  }

  @override
  Future<PerlicaSyncPrivateState> loadState() => _serial(() async {
    _requireOpen();
    return _storage(() async => _decode(
      await _channel.invokeMethod<Object?>('loadState'),
    ));
  });

  @override
  Future<void> saveState(PerlicaSyncPrivateState state) => _serial(() async {
    _requireOpen(cleanup: state.peer == null);
    final wire = _encode(state);
    await _storage(() async {
      _ack(await _channel.invokeMethod<Object?>('saveState', wire));
      if (state.peer == null) _closed = true;
    });
  });

  /// Separate explicit cleanup can be attempted even after a storage failure.
  /// An error is not a successful revocation; do not automatically retry.
  Future<void> erase({required bool exactConsent}) => _serial(() async {
    _requireOpen(cleanup: true);
    if (!exactConsent) throw StateError('explicit erase consent required');
    await _storage(() async {
      _ack(await _channel.invokeMethod<Object?>('erase', {'exactConsent': true}));
      _closed = true;
    });
  });

  Future<void> close() => _serial(() async {
    if (_closed) return;
    _closed = true;
    _ack(await _channel.invokeMethod<Object?>('close'));
  });

  static Never _bad() => throw const FormatException('invalid sync vault v1');
  static void _ack(Object? value) { if (value != true) _bad(); }

  static Map<Object?, Object?> _fields(Object? value, List<String> names) {
    if (value is! Map || value.length != names.length ||
        names.any((name) => !value.containsKey(name))) _bad();
    return Map<Object?, Object?>.from(value);
  }

  static int _integer(Object? value, {int minimum = 0}) {
    if (value is! int || value < minimum || !isPerlicaSyncInteger(value)) _bad();
    return value;
  }

  static String _text(Object? value) {
    if (value is! String) _bad();
    return value;
  }

  static bool _syntheticAddress(String address) =>
      address == 'loopback://synthetic-host' || address == 'synthetic://loopback';

  static void _validatePeer(PerlicaPeerRef peer) {
    if (!peer.isValid || !_syntheticAddress(peer.address)) _bad();
  }

  static void _validateTurn(PerlicaConfirmedTurn turn) {
    if (!isPerlicaSyncId(turn.id) ||
        !isPerlicaSyncInteger(turn.observedTimelineVersion) ||
        !isPerlicaSyncUserInput(turn.user) || _sensitive.hasMatch(turn.user)) _bad();
  }

  static void _validateState(PerlicaSyncPrivateState state) {
    final peer = state.peer;
    if (peer != null) _validatePeer(peer);
    if (state.queue.length > maxPendingTurns ||
        (peer == null && state.queue.isNotEmpty)) _bad();
    final ids = <String>{};
    for (final turn in state.queue) {
      _validateTurn(turn);
      if (!ids.add(turn.id)) _bad();
    }
  }

  static Map<String, Object?> _encode(PerlicaSyncPrivateState state) {
    _validateState(state);
    final peer = state.peer;
    return {
      'format': _format,
      'peer': peer == null ? null : <String, Object?>{
        'address': peer.address,
        'identityRef': peer.identityRef,
        'deviceId': peer.deviceId,
        'generation': peer.generation,
      },
      'queue': state.queue.map((turn) => <String, Object?>{
        'id': turn.id,
        'user': turn.user,
        'observedTimelineVersion': turn.observedTimelineVersion,
      }).toList(growable: false),
    };
  }

  static PerlicaSyncPrivateState _decode(Object? value) {
    final row = _fields(value, ['format', 'peer', 'queue']);
    if (_integer(row['format']) != _format) _bad();
    PerlicaPeerRef? peer;
    if (row['peer'] != null) {
      final p = _fields(row['peer'], ['address', 'identityRef', 'deviceId', 'generation']);
      peer = PerlicaPeerRef(
        address: _text(p['address']),
        identityRef: _text(p['identityRef']),
        deviceId: _text(p['deviceId']),
        generation: _integer(p['generation'], minimum: 1),
      );
    }
    final queue = row['queue'];
    if (queue is! List || queue.length > maxPendingTurns ||
        (peer == null && queue.isNotEmpty)) _bad();
    final turns = queue.map((value) {
      final turn = _fields(value, ['id', 'user', 'observedTimelineVersion']);
      return PerlicaConfirmedTurn(
        id: _text(turn['id']),
        user: _text(turn['user']),
        observedTimelineVersion: _integer(turn['observedTimelineVersion']),
      );
    });
    final state = PerlicaSyncPrivateState(peer, turns);
    _validateState(state);
    return state;
  }
}
