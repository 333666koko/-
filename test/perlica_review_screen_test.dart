// SPDX-License-Identifier: GPL-3.0-only
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/perlica_screen.dart';
import 'package:luna/perlica/perlica_transport.dart';
import 'package:luna/perlica/sync_models.dart';
import 'package:luna/perlica/sync_protocol.dart';
import 'package:luna/perlica/sync_session.dart' show PerlicaSyncSession;
import 'package:luna/perlica/sync_settlement.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';
import 'package:luna/widgets/luna_chat_feed.dart';

const _peer = PerlicaPeerRef(
  address: 'loopback://synthetic-review-host',
  identityRef: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
  generation: 1,
);
const _deployment = 'cccccccccccccccccccccccccccccccc';
const _pendingId = 'dddddddddddddddddddddddddddddddd';
const _pendingBody = '合成待对账正文';
const _savedBody = '合成已保存独立正文';
const _entry = '核对并封口';
const _title = '核对并封口此条？';
const _confirm = '确认核对并封口';
const _open = '打开小佩';
const int _issuedAt = 1700000000000;

class _Host implements PerlicaSyncProtocol {
  var now = _issuedAt + 100;
  var version = 1;
  int appends = 0, pages = 0, lookups = 0;
  int challenges = 0, proofs = 0, resolves = 0, checks = 0;
  Completer<void>? receiptGate;

  @override
  Future<PerlicaSyncReply> exchange(PerlicaSyncRequest request) async {
    var status = PerlicaSyncReplyStatus.applied;
    if (request.operation == PerlicaSyncOperation.append) {
      appends++;
      expect(request.turn?.id, _pendingId);
      status = PerlicaSyncReplyStatus.unknown;
    } else if (request.turnId != null) {
      lookups++;
      expect(request.turnId, _pendingId);
      status = PerlicaSyncReplyStatus.notFound;
    } else {
      pages++;
    }
    final page = status == PerlicaSyncReplyStatus.applied;
    return PerlicaSyncReply(
      status: status,
      requestId: request.requestId,
      generation: _peer.generation,
      capability: PerlicaSyncCapability.chatOnly,
      leaseValid: true,
      lease: PerlicaSyncLease(
        deviceId: _peer.deviceId,
        identityRef: _peer.identityRef,
        address: _peer.address,
        generation: _peer.generation,
        phase: 'active',
        issuedAt: _issuedAt,
        expiresAt: _issuedAt + 60000,
        capability: PerlicaSyncCapability.chatOnly,
      ),
      timeline: PerlicaTimeline(
        enabled: page,
        version: version,
        turns: page
            ? const [
                PerlicaSavedTurn(
                  id: 'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee',
                  seq: 1,
                  user: _savedBody,
                  assistant: '合成已保存独立回复',
                  at: _issuedAt,
                ),
              ]
            : const [],
        hasMore: false,
      ),
    );
  }
}

Future<({PerlicaSyncSession session, PerlicaSyncPrivateStore store})>
_prepare(_Host host, {bool optedIn = true}) async {
  final scope = PerlicaSettlementScope(session: 'fixture', revision: '1', tab: 'fixture-tab');
  final token = Object();
  // The ports pass a synthetic receipt through the real session's state
  // machine. There are no keys, platform channels, network or disk operations.
  final PerlicaSyncPrivateStore store = optedIn
      ? MemoryPerlicaSettlementQueueStore(scope: scope, deploymentRef: _deployment)
      : MemoryPerlicaSyncPrivateStore();
  var serial = 0;
  final session = PerlicaSyncSession(
    protocol: host,
    privateStore: store,
    clock: () => host.now,
    requestIdFactory: () => (++serial).toRadixString(16).padLeft(32, '0'),
    settlement: !optedIn ? null : PerlicaSyncSettlement(
      scope: scope,
      deploymentRef: _deployment,
      activeScope: (_, _, _) => token,
      issueRequest: () async => PerlicaSettlementChallenge(
        requestId: (1000 + ++host.challenges).toRadixString(16).padLeft(32, '0'),
        issuedAt: host.now,
        expiresAt: host.now + 30000,
      ),
      signRequest: (_) async {
        host.proofs++;
        return 'fixture-proof';
      },
      resolve: (target, proof) async {
        host.resolves++;
        expect(proof, 'fixture-proof');
        final gate = host.receiptGate;
        if (gate != null) await gate.future;
        host.version++;
        return {
          ...target.toReceiptMetadata(PerlicaSettlementTerminal.fenced),
          'signature': 'fixture-signature',
        };
      },
      verifyReceipt: (_, _) async {
        host.checks++;
        return true;
      },
    ),
  );
  await session.rememberPeerReference(_peer);
  await session.refresh();
  final result = await session.queueConfirmedMessage(
    const PerlicaConfirmedTurn(
      id: _pendingId,
      user: _pendingBody,
      observedTimelineVersion: 1,
    ),
    explicitUserConfirmation: true,
  );
  expect(result, PerlicaSyncReplyStatus.unknown);
  expect(session.hasUnresolvedTurns, isTrue);
  return (session: session, store: store);
}

Widget _app(WidgetBuilder screen, {GlobalKey<NavigatorState>? navigator}) =>
    MaterialApp(
      navigatorKey: navigator,
      theme: buildLunaTheme(),
      home: Scaffold(body: Builder(builder: (context) => TextButton(
        onPressed: () => Navigator.of(context).push<void>(
          MaterialPageRoute<void>(builder: screen),
        ),
        child: const Text(_open),
      ))),
    );

Future<void> _tap(WidgetTester tester, String text) async {
  final target = find.text(text);
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _openSync(WidgetTester tester, PerlicaSyncSession session,
    {GlobalKey<NavigatorState>? navigator, bool refresh = true}) async {
  await tester.pumpWidget(_app((_) => PerlicaScreen(syncSession: session),
      navigator: navigator));
  await _tap(tester, _open);
  expect(find.text(_entry), findsNothing, reason: 'Route has not freshly verified');
  if (refresh) await _tap(tester, '刷新');
}

class _OldTransport implements PerlicaTransport {
  final sent = <String>[];
  @override
  Future<bool> probe(String key) async => true;
  @override
  Future<String> turn(String key, String text) async {
    sent.add(text);
    if (text == '状态') return '正式小佩已连接。只读模式。联想已开启。';
    throw StateError('synthetic disconnect');
  }

  @override
  void abort() {}
}

void main() {
  testWidgets('separate one-use confirmation, no body, no resend, and explicit refresh', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 680);
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final host = _Host()..receiptGate = Completer<void>();
    final fixture = await _prepare(host);
    await _openSync(tester, fixture.session);
    final review = find.text(_entry);
    await tester.tap(review);
    await tester.tap(review, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.text(_title), findsOneWidget);
    expect(find.textContaining('原文和编号交给已绑定的电脑做一致性核对'), findsOneWidget);
    expect(find.textContaining('本弹窗不显示原文'), findsOneWidget);
    expect(find.textContaining('不会把消息重新发给模型，也不表示先前没生成'), findsOneWidget);
    expect(find.textContaining('已经保存，不会删除'), findsOneWidget);
    expect(find.textContaining('阻止它迟到写入'), findsOneWidget);
    expect(find.textContaining(_pendingBody), findsNothing);
    expect(find.textContaining(_pendingId), findsNothing);
    expect(find.byType(LunaChatFeed), findsNothing);
    expect(tester.takeException(), isNull);
    expect(host.challenges, 1);
    expect(host.resolves, 0);
    final confirm = find.text(_confirm);
    await tester.ensureVisible(confirm);
    await tester.tap(confirm);
    await tester.tap(confirm, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(host.resolves, 1);
    expect(find.text(_entry), findsNothing);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, '刷新')).onPressed, isNull);
    expect(find.byType(TextField), findsNothing);
    final pagesBefore = host.pages;
    host.receiptGate!.complete();
    await tester.pumpAndSettle();
    expect(host.checks, 1);
    expect((await fixture.store.loadState()).queue, isEmpty);
    expect(find.textContaining('请手动刷新后再发送新消息'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(find.byType(LunaChatFeed), findsNothing);
    expect(host.pages, pagesBefore, reason: 'Success does not refresh itself');
    await _tap(tester, '刷新');
    expect(host.pages, pagesBefore + 1);
    expect(find.byType(TextField), findsOneWidget);
    expect(find.byType(LunaChatFeed), findsOneWidget);
    expect(find.text(_entry), findsNothing);
    expect(host.appends, 1, reason: 'Only the original unresolved append');
    await _tap(tester, '返回');
  });

  testWidgets('cancel and system back decline separately, leaving the original pending', (tester) async {
    final host = _Host();
    final fixture = await _prepare(host);
    final navigator = GlobalKey<NavigatorState>();
    await _openSync(tester, fixture.session, navigator: navigator);
    await _tap(tester, _entry);
    await _tap(tester, '取消');
    expect(find.text(_title), findsNothing);
    expect(find.textContaining('已取消本次核对'), findsOneWidget);
    await _tap(tester, _entry);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text(_title), findsNothing);
    await _tap(tester, _entry);
    // A route result is not the person's explicit button action.
    navigator.currentState!.pop<bool>(true);
    await tester.pumpAndSettle();
    expect(find.text(_title), findsNothing);
    expect(host.challenges, 3);
    expect(host.resolves, 0);
    expect(host.appends, 1);
    expect((await fixture.store.loadState()).queue.single.id, _pendingId);
    await _tap(tester, '返回');
  });

  testWidgets('replacing the injected session dismisses the old confirmation', (tester) async {
    final oldHost = _Host();
    final old = await _prepare(oldHost);
    final nextHost = _Host();
    final next = await _prepare(nextHost);
    final selected = ValueNotifier(old.session);
    await tester.pumpWidget(_app((_) => ValueListenableBuilder(
      valueListenable: selected,
      builder: (_, session, _) => PerlicaScreen(syncSession: session),
    )));
    await _tap(tester, _open);
    await _tap(tester, '刷新');
    await _tap(tester, _entry);
    selected.value = next.session;
    await tester.pumpAndSettle();
    expect(find.text(_title), findsNothing);
    expect(find.text(_entry), findsNothing);
    expect(find.byType(LunaChatFeed), findsNothing);
    expect(oldHost.resolves, 0);
    expect(nextHost.challenges, 0);
    expect(old.session.snapshot.timeline.turns, isEmpty);
    expect((await old.store.loadState()).queue.single.id, _pendingId);
    await _tap(tester, '返回');
    selected.dispose();
  });

  testWidgets('app loses focus: dismiss dialog and show no old body on resume', (tester) async {
    final host = _Host();
    final fixture = await _prepare(host);
    await _openSync(tester, fixture.session);
    await _tap(tester, _entry);
    final pagesBefore = host.pages;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text(_title), findsNothing);
    expect(find.text(_entry), findsNothing);
    expect(find.byType(LunaChatFeed), findsNothing);
    expect(fixture.session.snapshot.timeline.turns, isEmpty);
    expect(host.pages, pagesBefore);
    expect(host.resolves, 0);
    expect(host.appends, 1);
    await _tap(tester, '刷新');
    expect(find.text(_entry), findsOneWidget);
    expect((await fixture.store.loadState()).queue.single.id, _pendingId);
    await _tap(tester, '返回');
  });

  testWidgets('a route put above confirmation invalidates it even after going back', (tester) async {
    final host = _Host();
    final fixture = await _prepare(host);
    final navigator = GlobalKey<NavigatorState>();
    await _openSync(tester, fixture.session, navigator: navigator);
    await _tap(tester, _entry);
    unawaited(navigator.currentState!.push<void>(MaterialPageRoute<void>(
      builder: (_) => const Scaffold(body: Text('合成另一个页面')),
    )));
    await tester.pumpAndSettle();
    expect(find.text('合成另一个页面'), findsOneWidget);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.text(_title), findsNothing);
    expect(find.text(_entry), findsNothing);
    expect(find.byType(LunaChatFeed), findsNothing);
    expect(host.resolves, 0);
    expect((await fixture.store.loadState()).queue.single.id, _pendingId);
    await _tap(tester, '返回');
  });

  testWidgets('leaving after confirmation does not apply a late result to the old page', (tester) async {
    final host = _Host()..receiptGate = Completer<void>();
    final fixture = await _prepare(host);
    await _openSync(tester, fixture.session);
    await _tap(tester, _entry);
    await _tap(tester, _confirm);
    expect(host.resolves, 1);
    await _tap(tester, '返回');
    host.receiptGate!.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(PerlicaScreen.screenKey), findsNothing);
    expect((await fixture.store.loadState()).queue.single.id, _pendingId);
    await _tap(tester, _open);
    expect(find.byType(LunaChatFeed), findsNothing);
    expect(find.text(_entry), findsNothing);
    expect(find.text(_title), findsNothing);
    expect(find.textContaining('已核对此条'), findsNothing);
    expect(host.appends, 1);
    await _tap(tester, '返回');
  });

  testWidgets('a lease expiring in the dialog cannot authorize a seal', (tester) async {
    final host = _Host();
    final fixture = await _prepare(host);
    await _openSync(tester, fixture.session);
    await _tap(tester, _entry);
    host.now = _issuedAt + 60000;
    // Tap immediately, before the page's periodic status polling.
    await _tap(tester, _confirm);
    expect(find.text(_title), findsNothing);
    expect(find.text(_entry), findsNothing);
    expect(find.textContaining('会话已过期'), findsOneWidget);
    expect(find.byType(LunaChatFeed), findsNothing);
    expect(host.resolves, 0);
    await _tap(tester, '返回');
  });

  testWidgets('ordinary sync and old temporary-passphrase flow have no review entry', (tester) async {
    final host = _Host();
    final fixture = await _prepare(host, optedIn: false);
    await _openSync(tester, fixture.session);
    expect(host.lookups, 1);
    expect(fixture.session.hasUnresolvedTurns, isTrue);
    expect(fixture.session.canReviewUnresolved, isFalse);
    expect((await fixture.store.loadState()).queue.single.id, _pendingId);
    expect(find.text(_entry), findsNothing);
    await _tap(tester, '返回');

    const history = MethodChannel('com.luna.luna/perlica_history');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(history, (_) async => throw MissingPluginException());
    addTearDown(() => messenger.setMockMethodCallHandler(history, null));
    final transport = _OldTransport();
    await tester.pumpWidget(MaterialApp(
      theme: buildLunaTheme(), home: PerlicaScreen(transport: transport),
    ));
    expect(find.text(_entry), findsNothing);
    await tester.enterText(find.byType(TextField), 'A' * 32);
    await _tap(tester, '探测本机入口');
    await _tap(tester, '刷新状态');
    await _tap(tester, '本人确认进入');
    final composer = find.descendant(
      of: find.byType(LiquidGlassInputBar),
      matching: find.byType(TextField),
    );
    await tester.enterText(composer, '合成本次普通问题');
    // The composer builds its send button in response to a non-empty draft.
    await tester.pumpAndSettle();
    final send = find.byKey(LiquidGlassInputBar.sendButtonKey);
    expect(send, findsOneWidget);
    await tester.ensureVisible(send);
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(find.text('已在电脑核对'), findsOneWidget);
    expect(find.text(_entry), findsNothing);
    expect(find.text(_title), findsNothing);
    expect(transport.sent, ['状态', '合成本次普通问题']);
  });
}
