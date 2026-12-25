// SPDX-License-Identifier: GPL-3.0-only
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/sync_models.dart';
import 'package:luna/perlica/sync_protocol.dart';
import 'package:luna/perlica/sync_session.dart';
import 'package:luna/perlica/sync_vault.dart';

const _channel = MethodChannel('com.luna.luna/perlica_sync_vault');
const _peer = PerlicaPeerRef(
  address: 'loopback://synthetic-host',
  identityRef: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
  generation: 1,
);
const _turn = PerlicaConfirmedTurn(
  id: '0123456789abcdef0123456789abcdef',
  user: '今天想学习数学。',
  observedTimelineVersion: 2,
);
final _empty = <String, Object?>{'format': 1, 'peer': null, 'queue': []};

// Channel fixture only. It cannot touch Android, keys, real files or network.
// Does not simulate authenticated encryption or demonstrate AtomicFile durability.
class _Fixture {
  bool opened = false;
  bool fail = false;
  Object? state = _empty;
  final calls = <MethodCall>[];

  Future<Object?> call(MethodCall call) async {
    calls.add(call);
    switch (call.method) {
      case 'open':
        expect(call.arguments, {'exactConsent': true, 'syntheticOnly': true});
        if (opened) throw PlatformException(code: 'SYNC_VAULT_CLOSED');
        opened = true;
        return true;
      case 'close':
        opened = false;
        return true;
      case 'erase':
        expect(call.arguments, {'exactConsent': true});
        state = _empty;
        opened = false;
        return true;
      case 'saveState':
        if (!opened || fail) throw PlatformException(code: 'SYNC_VAULT_FAILED');
        state = call.arguments;
        if ((state as Map)['peer'] == null) opened = false;
        return true;
      case 'loadState':
        if (!opened || fail) throw PlatformException(code: 'SYNC_VAULT_FAILED');
        return state;
      default:
        throw MissingPluginException();
    }
  }
}

class _NoTransport implements PerlicaSyncProtocol {
  @override
  Future<PerlicaSyncReply> exchange(PerlicaSyncRequest request) async =>
      throw StateError('fixture must never send');
}

Future<AndroidPerlicaSyncPrivateStore> _open() =>
    AndroidPerlicaSyncPrivateStore.open(exactConsent: true, syntheticOnly: true);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _Fixture fixture;
  setUp(() {
    fixture = _Fixture();
    messenger.setMockMethodCallHandler(_channel, fixture.call);
  });
  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  test('disabled until explicit synthetic opt-in; no implicit platform call', () async {
    await expectLater(AndroidPerlicaSyncPrivateStore.open(
      exactConsent: false, syntheticOnly: true,
    ), throwsStateError);
    await expectLater(AndroidPerlicaSyncPrivateStore.open(
      exactConsent: true, syntheticOnly: false,
    ), throwsStateError);
    expect(fixture.calls, isEmpty);
    final vault = await _open();
    expect(fixture.calls.single.method, 'open');
    await expectLater(_open(), throwsA(isA<PlatformException>()));
    expect((await vault.loadState()).peer, isNull);
    await vault.close();
    await expectLater(vault.loadState(), throwsStateError);
  });

  test('narrow wire and cold restore of unknown reservation; no resend', () async {
    final first = await _open();
    await first.saveState(PerlicaSyncPrivateState(_peer, []));
    await first.saveState(PerlicaSyncPrivateState(_peer, [_turn]));
    expect(fixture.calls.last.arguments, {
      'format': 1,
      'peer': {
        'address': _peer.address, 'identityRef': _peer.identityRef,
        'deviceId': _peer.deviceId, 'generation': 1,
      },
      'queue': [
        {'id': _turn.id, 'user': _turn.user, 'observedTimelineVersion': 2},
      ],
    });
    await first.close();
    await expectLater(first.loadState(), throwsStateError);
    final restored = await _open();
    final session = PerlicaSyncSession(protocol: _NoTransport(), privateStore: restored);
    await session.restorePeerReference();
    expect(session.snapshot.status, PerlicaSyncStatus.offline);
    expect(session.snapshot.timeline.turns, isEmpty);
    expect(session.hasUnresolvedTurns, isTrue);
    expect(await session.flush(_turn.id), PerlicaSyncReplyStatus.unknown);
    await session.revoke();
    expect(session.snapshot.status, PerlicaSyncStatus.revoked);
    expect(fixture.state, _empty);
    await expectLater(restored.loadState(), throwsStateError);
    final later = await _open();
    expect((await later.loadState()).peer, isNull);
    expect((await later.loadState()).queue, isEmpty);
    await later.close();
  });

  test('reject live addresses, duplicates, sensitive/control/oversized text before channel', () async {
    final vault = await _open();
    final badAddresses = [
      'https://user:password@example.com', 'loopback://synthetic-host?token=abc',
      '192.168.1.1', 'synthetic://loopback/path',
    ];
    for (final address in badAddresses) {
      await expectLater(vault.saveState(PerlicaSyncPrivateState(PerlicaPeerRef(
        address: address, identityRef: _peer.identityRef,
        deviceId: _peer.deviceId, generation: 1,
      ), [])), throwsFormatException);
    }
    for (final text in [
      '我的密码是12345', 'bearer abc', '请执行工具', '引用网页说如下',
      '我的身份证是假的', '\u0000abc', ' ', List.filled(2001, 'a').join(),
    ]) {
      await expectLater(vault.saveState(PerlicaSyncPrivateState(_peer, [
        PerlicaConfirmedTurn(id: _turn.id, user: text, observedTimelineVersion: 2),
      ])), throwsFormatException);
    }
    await expectLater(vault.saveState(PerlicaSyncPrivateState(_peer, [_turn, _turn])), throwsFormatException);
    expect(fixture.calls.single.method, 'open');
    await vault.close();
  });

  test('malformed state fails closed; no coercion or empty-memory fallback', () async {
    final invalidStates = <Object?>[
      null, {'format': 1, 'peer': null, 'queue': [], 'token': 'synthetic'},
      {'format': 1.0, 'peer': null, 'queue': []},
      {'format': 1, 'peer': null, 'queue': [{}]},
      {'format': 1, 'peer': {}, 'queue': []},
      {'format': 2, 'peer': null, 'queue': []},
    ];
    for (final invalid in invalidStates) {
      final vault = await _open();
      fixture.state = invalid;
      await expectLater(vault.loadState(), throwsFormatException);
      final count = fixture.calls.length;
      await expectLater(vault.loadState(), throwsStateError);
      await expectLater(vault.saveState(PerlicaSyncPrivateState(_peer, [])), throwsStateError);
      expect(fixture.calls.length, count);
      await expectLater(vault.erase(exactConsent: false), throwsStateError);
      await vault.erase(exactConsent: true);
    }
  });

  test('storage failures block later ordinary requests; explicit cleanup only', () async {
    final vault = await _open();
    fixture.fail = true;
    await expectLater(vault.saveState(PerlicaSyncPrivateState(_peer, [])), throwsA(isA<PlatformException>()));
    await expectLater(vault.loadState(), throwsStateError);
    expect(fixture.calls.map((call) => call.method), ['open', 'saveState']);
    await vault.erase(exactConsent: true);
    expect(fixture.state, _empty);
  });

  test('pending operations serialize with revocation and cannot revive state', () async {
    final vault = await _open();
    final write = vault.saveState(PerlicaSyncPrivateState(_peer, []));
    final revoke = vault.saveState(PerlicaSyncPrivateState(null, []));
    final lateWrite = vault.saveState(PerlicaSyncPrivateState(_peer, []));
    final rejection = expectLater(lateWrite, throwsStateError);
    await write;
    await revoke;
    await rejection;
    expect(fixture.calls.map((call) => call.method), ['open', 'saveState', 'saveState']);
    expect(fixture.state, _empty);
  });

  test('session rebind saves a different opaque peer and no previous queue', () async {
    final first = await _open();
    await first.saveState(PerlicaSyncPrivateState(_peer, []));
    await first.saveState(PerlicaSyncPrivateState(_peer, [_turn]));
    await first.close();
    final vault = await _open();
    final session = PerlicaSyncSession(protocol: _NoTransport(), privateStore: vault);
    await session.restorePeerReference();
    expect(session.hasUnresolvedTurns, isTrue);
    final other = PerlicaPeerRef(
      address: 'synthetic://loopback', identityRef: _peer.identityRef,
      deviceId: _peer.deviceId, generation: 1,
    );
    await session.rememberPeerReference(other);
    expect(session.hasUnresolvedTurns, isFalse);
    final saved = await vault.loadState();
    expect(saved.peer?.sameBinding(other), isTrue);
    expect(saved.queue, isEmpty);
    await vault.close();
  });
}
