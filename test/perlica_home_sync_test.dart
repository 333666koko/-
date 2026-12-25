// SPDX-License-Identifier: GPL-3.0-only
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/luna_home_page.dart';
import 'package:luna/perlica/perlica_screen.dart';
import 'package:luna/perlica/perlica_transport.dart';
import 'package:luna/perlica/sync_entry.dart';
import 'package:luna/perlica/sync_models.dart';
import 'package:luna/perlica/sync_protocol.dart';
import 'package:luna/perlica/sync_session.dart';
import 'package:luna/screens/luna_chat_list_screen.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';
import 'package:luna/widgets/luna_chat_feed.dart';

const _peer = PerlicaPeerRef(
  address: 'loopback://synthetic-host',
  identityRef: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
  generation: 1,
);
const _old = '合成首页历史';
const _oldAnswer = '合成首页答复';
const _question = '合成首页普通问题';
const _answer = '合成电脑权威回复';

class _LegacySpy implements PerlicaTransport {
  final calls = <String>[];
  @override
  Future<bool> probe(String key) async {
    calls.add('probe');
    throw StateError('legacy route must not be selected');
  }
  @override
  Future<String> turn(String key, String text) async {
    calls.add(text);
    throw StateError('legacy route must not be selected');
  }
  @override
  void abort() => calls.add('abort');
}

class _HomeComputer implements PerlicaSyncProtocol {
  _HomeComputer(this.capability);
  final PerlicaSyncCapability capability;
  final issuedAt = DateTime.now().millisecondsSinceEpoch - 100;
  final requests = <PerlicaSyncRequest>[];
  final turns = <PerlicaSavedTurn>[];
  bool online = true;
  bool failAppend = false;
  bool revoked = false;
  int version = 1;

  List<PerlicaSyncRequest> get appends => requests
      .where((request) => request.operation == PerlicaSyncOperation.append)
      .toList(growable: false);

  @override
  Future<PerlicaSyncReply> exchange(PerlicaSyncRequest request) async {
    requests.add(request);
    if (!online) throw StateError('synthetic host offline');
    final lease = PerlicaSyncLease(
      deviceId: request.peerRef.deviceId,
      identityRef: request.peerRef.identityRef,
      address: request.peerRef.address,
      generation: request.peerRef.generation,
      phase: revoked ? 'revoked' : 'active',
      issuedAt: issuedAt,
      expiresAt: issuedAt + 60000,
      capability: capability,
    );
    PerlicaSyncReply reply(PerlicaSyncReplyStatus status,
        List<PerlicaSavedTurn> page, {PerlicaSavedTurn? turn}) {
      return PerlicaSyncReply(
        status: status,
        timeline: PerlicaTimeline(
          enabled: status == PerlicaSyncReplyStatus.applied,
          version: version,
          turns: page,
          hasMore: false,
        ),
        requestId: request.requestId,
        generation: request.peerRef.generation,
        capability: capability,
        lease: lease,
        leaseValid: !revoked,
        turn: turn,
      );
    }
    if (revoked) return reply(PerlicaSyncReplyStatus.revoked, const []);
    if (request.operation == PerlicaSyncOperation.append) {
      if (failAppend) throw StateError('synthetic unknown append');
      final input = request.turn!;
      expect(capability, PerlicaSyncCapability.chatOnly);
      expect(request.observedTimelineVersion, version);
      final saved = PerlicaSavedTurn(
        id: input.id,
        seq: ++version,
        user: input.user,
        assistant: _answer,
        at: 1700000003000,
      );
      turns.add(saved);
      return reply(PerlicaSyncReplyStatus.applied, [saved], turn: saved);
    }
    if (request.turnId != null) {
      final found = turns.where((turn) => turn.id == request.turnId).toList();
      if (found.isNotEmpty) {
        return reply(PerlicaSyncReplyStatus.applied, found, turn: found.single);
      }
      return reply(PerlicaSyncReplyStatus.notFound, const []);
    }
    return reply(PerlicaSyncReplyStatus.applied, List.of(turns));
  }
}

PerlicaSyncSession _session(_HomeComputer computer,
    PerlicaSyncPrivateStore store) {
  var requestSerial = 0;
  return PerlicaSyncSession(
    protocol: computer,
    privateStore: store,
    requestIdFactory: () => (++requestSerial).toRadixString(16).padLeft(32, '0'),
  );
}

Widget _home(PerlicaSyncEntryOwner? owner) => MaterialApp(
  theme: buildLunaTheme(),
  home: LunaHomePage(perlicaSyncOwner: owner),
);

Future<void> _open(WidgetTester tester) async {
  expect(find.byKey(LunaChatListScreen.screenKey), findsOneWidget);
  await tester.tap(find.byKey(const Key('perlica_inbox_tile')));
  await tester.pumpAndSettle();
  expect(find.byKey(PerlicaScreen.screenKey), findsOneWidget);
}

Future<void> _tap(WidgetTester tester, String text) async {
  await tester.tap(find.text(text));
  await tester.pumpAndSettle();
}

List<String> _feed(WidgetTester tester) => tester.widgetList<LunaChatFeed>(
      find.byType(LunaChatFeed),
    ).expand((feed) => feed.messages.map((message) => message.text)).toList();

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const vault = MethodChannel('com.luna.luna/vault');
  setUp(() {
    messenger.setMockMethodCallHandler(vault, (call) async {
      if (call.method == 'loadAgreementVersion') return 1;
      throw MissingPluginException();
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(vault, null));

  testWidgets('real Home tile injects the same owner session across route reentry',
      (tester) async {
    final computer = _HomeComputer(PerlicaSyncCapability.chatOnly);
    computer.turns.add(const PerlicaSavedTurn(
      id: '11111111111111111111111111111111',
      seq: 1,
      user: _old,
      assistant: _oldAnswer,
      at: 1700000000000,
    ));
    computer.version = 2;
    final session = _session(computer, MemoryPerlicaSyncPrivateStore());
    await session.rememberPeerReference(_peer);
    final owner = PerlicaSyncEntryOwner(session);
    final legacy = _LegacySpy();
    await tester.pumpWidget(_home(owner));
    await _open(tester);
    expect(find.text('临时口令'), findsNothing);
    expect(computer.requests, isEmpty);
    await _tap(tester, '刷新');
    expect(_feed(tester), contains(_old));
    await _tap(tester, '返回');
    expect(find.byKey(LunaChatListScreen.screenKey), findsOneWidget);
    await _open(tester);
    expect(_feed(tester), isEmpty);
    await _tap(tester, '刷新');
    expect(_feed(tester), contains(_old));
    expect(computer.requests.where((r) => r.operation == PerlicaSyncOperation.read),
        hasLength(2));
    expect(legacy.calls, isEmpty);
  });

  testWidgets('explicit cold restore keeps the Home route offline until refresh',
      (tester) async {
    final computer = _HomeComputer(PerlicaSyncCapability.readOnly);
    computer.turns.add(const PerlicaSavedTurn(
      id: '33333333333333333333333333333333',
      seq: 1,
      user: _old,
      assistant: _oldAnswer,
      at: 1700000004000,
    ));
    computer.version = 1;
    final store = MemoryPerlicaSyncPrivateStore();
    final first = _session(computer, store);
    await first.rememberPeerReference(_peer);
    final firstOwner = PerlicaSyncEntryOwner(first);
    firstOwner.dispose();

    // A new owner is a cold in-memory session. Explicit restore only loads the
    // opaque binding; it must not create a request or expose host history.
    final restored = _session(computer, store);
    final restoredOwner = PerlicaSyncEntryOwner(restored);
    await restoredOwner.restore();
    await tester.pumpWidget(_home(restoredOwner));
    await _open(tester);
    expect(computer.requests, isEmpty);
    expect(_feed(tester), isEmpty);
    expect(restored.snapshot.status, PerlicaSyncStatus.offline);
    await _tap(tester, '刷新');
    expect(computer.requests, hasLength(1));
    expect(_feed(tester), contains(_old));
    await _tap(tester, '返回');
  });

  testWidgets('unpaired or cleared owner never falls back to the legacy bridge',
      (tester) async {
    final computer = _HomeComputer(PerlicaSyncCapability.readOnly);
    final session = _session(computer, MemoryPerlicaSyncPrivateStore());
    final owner = PerlicaSyncEntryOwner(session);
    await tester.pumpWidget(_home(owner));
    await _open(tester);
    expect(find.text('尚无小佩专用配对。'), findsOneWidget);
    expect(find.text('探测本机入口'), findsNothing);
    await owner.clearBinding();
    await tester.pumpAndSettle();
    expect(find.byKey(LunaChatListScreen.screenKey), findsOneWidget);
    await _open(tester);
    expect(find.text('小佩专用会话已撤权，页面正文已清除。'), findsOneWidget);
    expect(find.text('探测本机入口'), findsNothing);
    expect(computer.requests, isEmpty);
  });

  testWidgets('unknown append reentry only reads and never automatically retries',
      (tester) async {
    final computer = _HomeComputer(PerlicaSyncCapability.chatOnly)
      ..failAppend = true;
    final store = MemoryPerlicaSyncPrivateStore();
    final session = _session(computer, store);
    await session.rememberPeerReference(_peer);
    final owner = PerlicaSyncEntryOwner(session);
    await tester.pumpWidget(_home(owner));
    await _open(tester);
    await _tap(tester, '刷新');
    await tester.enterText(find.byType(TextField), _question);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(LiquidGlassInputBar.sendButtonKey));
    await tester.pumpAndSettle();
    expect(computer.appends, hasLength(1));
    expect(session.hasUnresolvedTurns, isTrue);
    await _tap(tester, '返回');
    await _open(tester);
    expect(_feed(tester), isEmpty);
    await _tap(tester, '刷新');
    expect(computer.appends, hasLength(1));
    expect(computer.requests.where((r) => r.operation == PerlicaSyncOperation.read),
        hasLength(3));
    final reads = computer.requests.where((r) => r.operation == PerlicaSyncOperation.read).toList();
    expect(reads.map((r) => r.turnId), [null, null, computer.appends.single.turn!.id]);
    expect(session.hasUnresolvedTurns, isTrue);
    expect(_feed(tester), isEmpty);
  });

  testWidgets('offline owner clear removes route and does not expose cached body',
      (tester) async {
    final computer = _HomeComputer(PerlicaSyncCapability.readOnly);
    computer.turns.add(const PerlicaSavedTurn(
      id: '22222222222222222222222222222222',
      seq: 1,
      user: _old,
      assistant: _oldAnswer,
      at: 1700000001000,
    ));
    computer.version = 1;
    final session = _session(computer, MemoryPerlicaSyncPrivateStore());
    await session.rememberPeerReference(_peer);
    final owner = PerlicaSyncEntryOwner(session);
    await tester.pumpWidget(_home(owner));
    await _open(tester);
    await _tap(tester, '刷新');
    expect(_feed(tester), contains(_old));
    computer.online = false;
    await owner.clearBinding();
    await tester.pumpAndSettle();
    expect(find.byKey(LunaChatListScreen.screenKey), findsOneWidget);
    await _open(tester);
    expect(_feed(tester), isEmpty);
    expect(find.text('小佩专用会话已撤权，页面正文已清除。'), findsOneWidget);
    expect(computer.requests.where((r) => r.operation == PerlicaSyncOperation.read),
        hasLength(1));
  });

  testWidgets('rapid double tap opens one owned route only', (tester) async {
    final session = _session(_HomeComputer(PerlicaSyncCapability.readOnly),
        MemoryPerlicaSyncPrivateStore());
    final owner = PerlicaSyncEntryOwner(session);
    await tester.pumpWidget(_home(owner));
    expect(find.byKey(LunaChatListScreen.screenKey), findsOneWidget);
    final tile = find.byKey(const Key('perlica_inbox_tile'));
    final center = tester.getCenter(tile);
    await tester.tap(tile);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(center);
    await tester.pumpAndSettle();
    expect(find.byKey(PerlicaScreen.screenKey), findsOneWidget);
    expect(find.text('返回'), findsOneWidget);
    await _tap(tester, '返回');
    expect(find.byKey(LunaChatListScreen.screenKey), findsOneWidget);
  });

  testWidgets('owner switch removes only its page beneath an unrelated dialog',
      (tester) async {
    final first = PerlicaSyncEntryOwner(_session(
        _HomeComputer(PerlicaSyncCapability.readOnly), MemoryPerlicaSyncPrivateStore()));
    final second = PerlicaSyncEntryOwner(_session(
        _HomeComputer(PerlicaSyncCapability.readOnly), MemoryPerlicaSyncPrivateStore()));
    await tester.pumpWidget(_home(first));
    await _open(tester);
    final dialog = showDialog<void>(
      context: tester.element(find.byKey(PerlicaScreen.screenKey)),
      builder: (context) => const AlertDialog(title: Text('独立覆盖层')),
    );
    await tester.pumpAndSettle();
    expect(find.text('独立覆盖层'), findsOneWidget);
    await tester.pumpWidget(_home(second));
    await tester.pumpAndSettle();
    expect(find.text('独立覆盖层'), findsOneWidget,
        reason: 'Owner switch removes exactly its page, not the dialog above it');
    expect(find.byKey(PerlicaScreen.screenKey), findsNothing);
    Navigator.of(tester.element(find.text('独立覆盖层'))).pop();
    await tester.pumpAndSettle();
    await dialog;
    expect(find.byKey(LunaChatListScreen.screenKey), findsOneWidget);
  });

  testWidgets('failed local revocation fences route and prevents old binding revival',
      (tester) async {
    final store = MemoryPerlicaSyncPrivateStore();
    final computer = _HomeComputer(PerlicaSyncCapability.readOnly);
    computer.turns.add(const PerlicaSavedTurn(
      id: '44444444444444444444444444444444',
      seq: 1,
      user: _old,
      assistant: _oldAnswer,
      at: 1700000005000,
    ));
    computer.version = 1;
    final session = _session(computer, store);
    await session.rememberPeerReference(_peer);
    final owner = PerlicaSyncEntryOwner(session);
    await tester.pumpWidget(_home(owner));
    await _open(tester);
    await _tap(tester, '刷新');
    expect(_feed(tester), contains(_old));
    await _tap(tester, '返回');
    owner.dispose();
    // Fail the durable revoke after the synchronous in-memory fence.
    final failingStore = _FailNextSaveStore(store);
    final failingSession = _session(computer, failingStore);
    await failingSession.restorePeerReference();
    final failingOwner = PerlicaSyncEntryOwner(failingSession);
    await tester.pumpWidget(_home(failingOwner));
    await _open(tester);
    final firstClear = failingOwner.clearBinding();
    final secondClear = failingOwner.clearBinding();
    expect(identical(firstClear, secondClear), isTrue);
    await expectLater(firstClear, throwsStateError);
    await tester.pumpAndSettle();
    expect(find.byKey(LunaChatListScreen.screenKey), findsOneWidget);
    expect(failingOwner.revoked, isTrue);
    expect(failingOwner.lastError, isA<Object>());
    await _open(tester);
    expect(find.text('尚无小佩专用配对。'), findsNothing);
    expect(find.text('本机撤权结果未明；旧会话已封闭。'), findsOneWidget);
    expect(_feed(tester), isEmpty);
    expect(computer.requests.where((r) => r.operation == PerlicaSyncOperation.read),
        hasLength(1));
  });
}

class _FailNextSaveStore implements PerlicaSyncPrivateStore {
  _FailNextSaveStore(this.inner);
  final PerlicaSyncPrivateStore inner;
  var fail = true;
  @override
  Future<PerlicaSyncPrivateState> loadState() => inner.loadState();
  @override
  Future<void> saveState(PerlicaSyncPrivateState state) async {
    if (fail && state.peer == null) {
      fail = false;
      throw StateError('synthetic local erase failure');
    }
    await inner.saveState(state);
  }
}
