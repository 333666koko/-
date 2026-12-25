// SPDX-License-Identifier: GPL-3.0-only
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/inbox_tile.dart';
import 'package:luna/perlica/perlica_screen.dart';
import 'package:luna/perlica/perlica_transport.dart';
import 'package:luna/perlica/sync_models.dart';
import 'package:luna/perlica/sync_protocol.dart';
import 'package:luna/perlica/sync_session.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';
import 'package:luna/widgets/luna_chat_feed.dart';
import 'package:luna/widgets/luna_page_route.dart';

const _peer = PerlicaPeerRef(
  address: 'loopback://synthetic-host',
  identityRef: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
  generation: 1,
);
const _secretFixture = '合成旧记录甲';
const _answer = '电脑权威答复乙';
const _question = '请解释下一步';

class _LegacySpy implements PerlicaTransport {
  final calls = <String>[];
  @override
  Future<bool> probe(String key) async {
    calls.add('probe');
    throw StateError('legacy transport must not be used');
  }

  @override
  Future<String> turn(String key, String text) async {
    calls.add(text);
    throw StateError('legacy transport must not be used');
  }

  @override
  void abort() => calls.add('abort');
}

/// Only this synthetic computer generates assistant text. The actual Dart
/// session, native route, feed, composer, privacy gates and queue are not mocked.
class _Computer implements PerlicaSyncProtocol {
  _Computer(this.capability);
  final PerlicaSyncCapability capability;
  final int _issuedAt = DateTime.now().millisecondsSinceEpoch - 100;
  PerlicaPeerRef peer = _peer;
  bool online = true;
  bool revoked = false;
  int version = 2;
  final requests = <PerlicaSyncRequest>[];
  final turns = <PerlicaSavedTurn>[
    const PerlicaSavedTurn(
      id: '11111111111111111111111111111111', seq: 1,
      user: _secretFixture, assistant: '合成旧答复甲', at: 1700000000000,
    ),
    const PerlicaSavedTurn(
      id: '22222222222222222222222222222222', seq: 2,
      user: '合成记录二', assistant: '合成答复二', at: 1700000001000,
    ),
  ];
  Completer<void>? appendGate;
  List<PerlicaSyncRequest> get appends => requests
      .where((r) => r.operation == PerlicaSyncOperation.append).toList();

  @override
  Future<PerlicaSyncReply> exchange(PerlicaSyncRequest request) async {
    requests.add(request);
    if (!online) throw StateError('fixture offline');
    expect(request.peerRef.generation, peer.generation);
    final lease = PerlicaSyncLease(
      deviceId: peer.deviceId, identityRef: peer.identityRef,
      address: peer.address, generation: peer.generation,
      phase: revoked ? 'revoked' : 'active',
      issuedAt: _issuedAt, expiresAt: _issuedAt + 60000,
      capability: capability,
    );
    PerlicaSyncReply result(PerlicaSyncReplyStatus status,
        List<PerlicaSavedTurn> page, {PerlicaSavedTurn? turn}) => PerlicaSyncReply(
          status: status,
          timeline: PerlicaTimeline(enabled: status == PerlicaSyncReplyStatus.applied,
              version: version,
              turns: page, hasMore: false),
          requestId: request.requestId,
          generation: peer.generation,
          capability: capability,
          lease: lease,
          leaseValid: !revoked,
          turn: turn,
        );
    if (revoked) return result(PerlicaSyncReplyStatus.revoked, const []);
    if (request.operation == PerlicaSyncOperation.append) {
      final input = request.turn!;
      final gate = appendGate;
      if (gate != null) await gate.future;
      expect(capability, PerlicaSyncCapability.chatOnly);
      expect(request.observedTimelineVersion, version);
      version++;
      final saved = PerlicaSavedTurn(id: input.id, seq: version,
          user: input.user, assistant: _answer, at: 1700000002000);
      turns.add(saved);
      return result(PerlicaSyncReplyStatus.applied, [saved], turn: saved);
    }
    if (request.turnId != null) {
      for (final turn in turns) {
        if (turn.id == request.turnId) {
          return result(PerlicaSyncReplyStatus.applied, [turn], turn: turn);
        }
      }
      return result(PerlicaSyncReplyStatus.notFound, const []);
    }
    return result(PerlicaSyncReplyStatus.applied, List.of(turns));
  }
}

Widget _home(PerlicaSyncSession? sync, _LegacySpy legacy) => MaterialApp(
  theme: buildLunaTheme(),
  home: Scaffold(body: Builder(builder: (context) => PerlicaInboxTile(
    key: PerlicaInboxTile.tileKey, ink: Colors.black87, accent: Colors.teal,
    isLight: true, showDivider: false,
    onTap: () => Navigator.of(context).push<void>(LunaGlassPageRoute<void>(
      builder: (_) => PerlicaScreen(transport: legacy, syncSession: sync),
    )),
  ))),
);

Future<void> _open(WidgetTester tester) async {
  await tester.tap(find.byKey(PerlicaInboxTile.tileKey));
  await tester.pumpAndSettle();
  expect(find.byKey(PerlicaScreen.screenKey), findsOneWidget);
}

Future<void> _tap(WidgetTester tester, String text) async {
  await tester.tap(find.text(text));
  await tester.pumpAndSettle();
}

List<String> _bodies(WidgetTester tester) =>
    tester.widgetList<LunaChatFeed>(find.byType(LunaChatFeed))
        .expand((feed) => feed.messages.map((row) => row.text)).toList();

PerlicaSyncSession _session(_Computer computer, MemoryPerlicaSyncPrivateStore store,
    {int Function()? clock}) {
  var id = 0;
  return PerlicaSyncSession(protocol: computer, privateStore: store, clock: clock,
      requestIdFactory: () => (++id).toRadixString(16).padLeft(32, '0'));
}

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const history = MethodChannel('com.luna.luna/perlica_history');
  final historyCalls = <String>[];
  setUp(() {
    historyCalls.clear();
    messenger.setMockMethodCallHandler(history, (call) async {
      historyCalls.add(call.method);
      throw MissingPluginException();
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(history, null));

  testWidgets('unbound native path has no dead newer-mode entry', (tester) async {
    final legacy = _LegacySpy();
    await tester.pumpWidget(_home(null, legacy));
    await _open(tester);
    expect(find.text('探测本机入口'), findsOneWidget);
    expect(find.text('小佩 · 专用会话'), findsNothing);
    expect(find.text('新版专用会话'), findsNothing);
    expect(legacy.calls, isEmpty);
  });

  testWidgets('first refresh shows authorized read-only history on native feed', (tester) async {
    final host = _Computer(PerlicaSyncCapability.readOnly);
    final store = MemoryPerlicaSyncPrivateStore();
    final session = _session(host, store);
    final legacy = _LegacySpy();
    await session.rememberPeerReference(_peer);
    await tester.pumpWidget(_home(session, legacy));
    await _open(tester);
    expect(host.requests, isEmpty);
    expect(_bodies(tester), isEmpty);
    expect(find.text('探测本机入口'), findsNothing);
    expect(find.text('历史'), findsNothing);
    expect(find.text('管理'), findsNothing);
    await _tap(tester, '刷新');
    expect(host.requests.single.operation, PerlicaSyncOperation.read);
    expect(_bodies(tester), [_secretFixture, '合成旧答复甲', '合成记录二', '合成答复二']);
    expect(find.text('只读历史：无发送授权。'), findsOneWidget);
    expect(find.byType(LiquidGlassInputBar), findsNothing);
    expect(find.text('发送'), findsNothing);
    expect(await store.loadQueue(), isEmpty);
    await _tap(tester, '返回');
    expect(find.byKey(PerlicaInboxTile.tileKey), findsOneWidget);
    expect(legacy.calls, isEmpty);
    expect(historyCalls, isEmpty);
  });

  testWidgets('computer commits reply; reentry, offline draft and local revocation', (tester) async {
    final host = _Computer(PerlicaSyncCapability.chatOnly);
    final store = MemoryPerlicaSyncPrivateStore();
    final session = _session(host, store);
    final legacy = _LegacySpy();
    await session.rememberPeerReference(_peer);
    await tester.pumpWidget(_home(session, legacy));
    await _open(tester);
    await _tap(tester, '刷新');
    await tester.enterText(find.byType(TextField), '口令：合成不可保存');
    await tester.pumpAndSettle();
    await _tap(tester, '发送');
    expect(find.textContaining('敏感内容及控制指令不会发送'), findsOneWidget);
    expect(host.appends, isEmpty);
    expect(await store.loadQueue(), isEmpty);
    await tester.enterText(find.byType(TextField), _question);
    await tester.pumpAndSettle();
    expect(host.appends, isEmpty);
    await _tap(tester, '发送');
    expect(host.appends, hasLength(1));
    expect(host.appends.single.turn!.user, _question);
    expect(host.appends.single.turn!.id, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(_bodies(tester), [_secretFixture, '合成旧答复甲', '合成记录二', '合成答复二', _question, _answer]);
    expect(await store.loadQueue(), isEmpty);
    await _tap(tester, '返回');
    expect(find.byKey(PerlicaInboxTile.tileKey), findsOneWidget);
    expect(session.snapshot.timeline.turns, isEmpty);
    await _open(tester);
    expect(_bodies(tester), isEmpty);
    await _tap(tester, '刷新');
    expect(_bodies(tester), contains(_answer));
    host.online = false;
    await _tap(tester, '刷新');
    expect(_bodies(tester), isEmpty);
    expect(find.text('本页草稿 · 不自动发送'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '合成离线草稿');
    await tester.pumpAndSettle();
    expect(find.text('发送'), findsNothing);
    expect(await store.loadQueue(), isEmpty);
    expect(host.appends, hasLength(1));
    host.online = true;
    await _tap(tester, '刷新');
    expect(_bodies(tester), contains(_answer));
    expect(host.appends, hasLength(1));
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '合成离线草稿');
    await _tap(tester, '撤权');
    await _tap(tester, '确认撤权');
    expect(_bodies(tester), isEmpty);
    expect(find.textContaining('页面正文已清除'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(await store.loadPeer(), isNull);
    expect(await store.loadQueue(), isEmpty);
    expect(host.appends, hasLength(1));
    await _tap(tester, '返回');
    await _open(tester);
    expect(_bodies(tester), isEmpty);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, '刷新')).onPressed, isNull);
    await _tap(tester, '返回');
    expect(legacy.calls, isEmpty);
    expect(historyCalls, isEmpty);
  });

  testWidgets('in-flight reply cannot resurrect content after revoke', (tester) async {
    final host = _Computer(PerlicaSyncCapability.chatOnly)..appendGate = Completer<void>();
    final store = MemoryPerlicaSyncPrivateStore();
    final session = _session(host, store);
    final legacy = _LegacySpy();
    await session.rememberPeerReference(_peer);
    await tester.pumpWidget(_home(session, legacy));
    await _open(tester);
    await _tap(tester, '刷新');
    await tester.enterText(find.byType(TextField), _question);
    await tester.pump();
    await _tap(tester, '发送');
    expect(host.appends, hasLength(1));
    expect(_bodies(tester), isNot(contains(_answer)));
    await _tap(tester, '撤权');
    await _tap(tester, '确认撤权');
    expect(_bodies(tester), isEmpty);
    host.appendGate!.complete();
    await tester.pumpAndSettle();
    expect(_bodies(tester), isEmpty);
    expect(find.textContaining('页面正文已清除'), findsOneWidget);
    expect(session.snapshot.timeline.turns, isEmpty);
    expect(await store.loadQueue(), isEmpty);
    expect(host.appends, hasLength(1));
    await _tap(tester, '返回');
    expect(legacy.calls, isEmpty);
    expect(historyCalls, isEmpty);
  });

  testWidgets('changed binding discards old draft and needs another refresh', (tester) async {
    final host = _Computer(PerlicaSyncCapability.chatOnly);
    final store = MemoryPerlicaSyncPrivateStore();
    final session = _session(host, store);
    final legacy = _LegacySpy();
    await session.rememberPeerReference(_peer);
    await tester.pumpWidget(_home(session, legacy));
    await _open(tester);
    await _tap(tester, '刷新');
    await tester.enterText(find.byType(TextField), '合成旧授权草稿');
    await tester.pumpAndSettle();
    host.peer = const PerlicaPeerRef(
      address: 'loopback://synthetic-host',
      identityRef: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
      generation: 2,
    );
    await session.rememberPeerReference(host.peer);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(_bodies(tester), isEmpty);
    expect(find.textContaining('旧草稿已清除'), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    expect(host.appends, isEmpty);
    await _tap(tester, '刷新');
    expect(_bodies(tester), contains(_secretFixture));
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    expect(host.appends, isEmpty);
    await _tap(tester, '返回');
    expect(legacy.calls, isEmpty);
    expect(historyCalls, isEmpty);
  });

  Future<void> background(WidgetTester tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
  }

  Future<void> foreground(WidgetTester tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
  }

  testWidgets('verified same binding resumes one read and restores ordinary draft only', (tester) async {
    final host = _Computer(PerlicaSyncCapability.chatOnly);
    final store = MemoryPerlicaSyncPrivateStore();
    final session = _session(host, store);
    final legacy = _LegacySpy();
    await session.rememberPeerReference(_peer);
    await tester.pumpWidget(_home(session, legacy));
    await _open(tester);
    await background(tester);
    await foreground(tester);
    expect(host.requests, isEmpty, reason: 'Never resume an unverified page');
    await _tap(tester, '刷新');
    await tester.enterText(find.byType(TextField), _question);
    await tester.pumpAndSettle();
    await background(tester);
    expect(session.snapshot.timeline.turns, isEmpty);
    expect(host.requests, hasLength(1));
    await foreground(tester);
    expect(host.requests, hasLength(2));
    expect(host.requests.last.operation, PerlicaSyncOperation.read);
    expect(_bodies(tester), contains(_secretFixture));
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, _question);
    expect(host.appends, isEmpty);
    expect(await store.loadQueue(), isEmpty);
    await tester.enterText(find.byType(TextField), '口令：合成敏感草稿');
    await tester.pumpAndSettle();
    await background(tester);
    await foreground(tester);
    expect(host.requests, hasLength(3));
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    expect(host.appends, isEmpty);
    await _tap(tester, '返回');
    expect(legacy.calls, isEmpty);
    expect(historyCalls, isEmpty);
  });

  testWidgets('resume version change or new binding invalidates old draft', (tester) async {
    final host = _Computer(PerlicaSyncCapability.chatOnly);
    final store = MemoryPerlicaSyncPrivateStore();
    final session = _session(host, store);
    final legacy = _LegacySpy();
    await session.rememberPeerReference(_peer);
    await tester.pumpWidget(_home(session, legacy));
    await _open(tester);
    await _tap(tester, '刷新');
    await tester.enterText(find.byType(TextField), _question);
    await tester.pumpAndSettle();
    await background(tester);
    host.version++;
    host.turns.removeAt(0);
    await foreground(tester);
    expect(host.requests, hasLength(2));
    expect(_bodies(tester), isNot(contains(_secretFixture)));
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    await tester.enterText(find.byType(TextField), _question);
    await tester.pumpAndSettle();
    await background(tester);
    const newPeer = PerlicaPeerRef(address: 'loopback://synthetic-host',
        identityRef: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', generation: 2);
    host.peer = newPeer;
    await session.rememberPeerReference(newPeer);
    await foreground(tester);
    expect(host.requests, hasLength(2), reason: 'Changed binding cannot auto-refresh');
    expect(_bodies(tester), isEmpty);
    await _tap(tester, '刷新');
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    expect(host.appends, isEmpty);
    await _tap(tester, '返回');
  });

  testWidgets('long background or expired lease cannot restore draft or auto-read', (tester) async {
    final host = _Computer(PerlicaSyncCapability.chatOnly);
    final store = MemoryPerlicaSyncPrivateStore();
    int now = host._issuedAt + 100;
    final session = _session(host, store, clock: () => now);
    final legacy = _LegacySpy();
    await session.rememberPeerReference(_peer);
    await tester.pumpWidget(_home(session, legacy));
    await _open(tester);
    await _tap(tester, '刷新');
    await tester.enterText(find.byType(TextField), _question);
    await tester.pumpAndSettle();
    await background(tester);
    await tester.pump(const Duration(seconds: 31));
    await foreground(tester);
    expect(host.requests, hasLength(1));
    expect(_bodies(tester), isEmpty);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    await _tap(tester, '刷新');
    await tester.enterText(find.byType(TextField), _question);
    await tester.pumpAndSettle();
    await background(tester);
    now = host._issuedAt + 60001;
    await foreground(tester);
    expect(host.requests, hasLength(2));
    expect(_bodies(tester), isEmpty);
    expect(find.byType(TextField), findsNothing);
    expect(host.appends, isEmpty);
    await _tap(tester, '返回');
  });
}
