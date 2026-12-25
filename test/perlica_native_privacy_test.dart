// SPDX-License-Identifier: GPL-3.0-only
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/perlica_screen.dart';
import 'package:luna/perlica/perlica_transport.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';
import 'package:luna/widgets/luna_chat_feed.dart';

const _channel = MethodChannel('com.luna.luna/perlica_history');
const _old = '合成旧正式记录';
const _reply = '合成旧正式答复';
const _user = '合成本次普通问题';
const _answer = '合成本次正式答复';
const _rows = [<String, Object>{'atMs': 1700000000000, 'userText': _old,
  'assistantText': _reply}];

class _OldHost implements PerlicaTransport {
  String status = '正式小佩已连接。只读模式。联想已开启。';
  final sent = <String>[];
  @override
  Future<bool> probe(String key) async => true;
  @override
  Future<String> turn(String key, String text) async {
    sent.add(text);
    if (text == '状态') return status;
    expect(text, _user);
    return _answer;
  }
  @override
  void abort() {}
}

class _HistoryFixture {
  bool enabled = true, consented = true;
  Completer<Object?>? loadGate, saveGate;
  final calls = <String>[];
  Future<Object?> handler(MethodCall call) async {
    calls.add(call.method);
    switch (call.method) {
      case 'getStatus':
        return {'enabled': enabled, 'consented': consented, 'count': 1};
      case 'loadEntries':
        return loadGate == null ? _rows : await loadGate!.future;
      case 'saveSuccessfulPair':
        return saveGate == null ? true : await saveGate!.future;
      case 'clear':
        enabled = false;
        consented = false;
        return true;
      default:
        throw MissingPluginException();
    }
  }
}

Finder _field(String label) => find.byWidgetPredicate((w) => w is TextField &&
    (w.decoration?.labelText == label || w.decoration?.hintText == label));
Finder _btn(String label) => find.widgetWithText(TextButton, label);
List<String> _feed(WidgetTester tester) => tester.widgetList<LunaChatFeed>(
    find.byType(LunaChatFeed)).expand((w) => w.messages.map((m) => m.text)).toList();

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _pair(WidgetTester tester, {bool synthetic = false}) async {
  await tester.enterText(_field('临时口令'), 'A' * 32);
  await _tap(tester, find.text('探测本机入口'));
  await _tap(tester, find.text('刷新状态'));
  if (!synthetic) await _tap(tester, find.text('本人确认进入'));
}

Future<void> _mount(WidgetTester tester, _OldHost host, _HistoryFixture history) async {
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_channel, history.handler);
  addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  await tester.pumpWidget(MaterialApp(theme: buildLunaTheme(), home: PerlicaScreen(transport: host)));
  await tester.pumpAndSettle();
}

Future<void> _backgroundAndReturn(WidgetTester tester) async {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
  await tester.pump();
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('disabled or unconsented local history is not read', (tester) async {
    final host = _OldHost();
    final history = _HistoryFixture()..enabled = false;
    await _mount(tester, host, history);
    await _tap(tester, _btn('历史'));
    expect(find.text(_old), findsNothing);
    expect(history.calls, isNot(contains('loadEntries')));
    await _tap(tester, _btn('关闭'));
    history.enabled = true;
    history.consented = false;
    await _tap(tester, _btn('历史'));
    expect(find.text(_old), findsNothing);
    expect(history.calls, isNot(contains('loadEntries')));
    await _tap(tester, _btn('关闭'));
  });

  testWidgets('opted-in history dialog remains usable on narrow large-text display', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    tester.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final host = _OldHost();
    final history = _HistoryFixture();
    await _mount(tester, host, history);
    await tester.ensureVisible(_btn('历史'));
    await _tap(tester, _btn('历史'));
    expect(find.text('小佩本机历史'), findsOneWidget);
    expect(find.text(_old), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _tap(tester, _btn('关闭'));
    expect(find.text('小佩本机历史'), findsNothing);
  });

  testWidgets('local opted-in history may be read, but never crosses to synthetic or another connection', (tester) async {
    final host = _OldHost();
    final history = _HistoryFixture();
    await _mount(tester, host, history);
    await _tap(tester, _btn('历史'));
    expect(find.text(_old), findsOneWidget);
    await _tap(tester, _btn('关闭'));
    host.status = '隔离文本桥已连接。联想已开启。不读取普通聊天记录。';
    await _pair(tester, synthetic: true);
    expect(_feed(tester), isEmpty);
    expect(tester.widget<TextButton>(_btn('历史')).onPressed, isNull);
    await tester.enterText(_field('输入一句话'), _user);
    await tester.pumpAndSettle();
    await _tap(tester, find.byKey(LiquidGlassInputBar.sendButtonKey));
    expect(history.calls, isNot(contains('saveSuccessfulPair')));
    expect(_feed(tester), isNot(contains(_old)));
    await _tap(tester, _btn('断开'));
    host.status = '正式小佩已连接。只读模式。联想已开启。';
    await _pair(tester);
    expect(_feed(tester), isEmpty);
    await _tap(tester, _btn('历史'));
    await _tap(tester, _btn('关闭'));
    expect(_feed(tester), contains(_old));
    await tester.enterText(_field('检索本机已授权历史'), _old);
    await tester.pumpAndSettle();
    await _backgroundAndReturn(tester);
    expect(find.text(_old), findsNothing);
    expect(find.byType(LunaChatFeed), findsNothing);
    final count = host.sent.length;
    await _pair(tester);
    expect(host.sent.length, count + 1);
    expect(_feed(tester), isEmpty);
    expect(tester.widget<TextField>(_field('检索本机已授权历史')).controller!.text, isEmpty);
  });

  testWidgets('delayed history load cannot open a dialog after background or a new connection', (tester) async {
    final host = _OldHost();
    final history = _HistoryFixture()..loadGate = Completer<Object?>();
    await _mount(tester, host, history);
    await _pair(tester);
    await _tap(tester, _btn('历史'));
    expect(history.calls, contains('loadEntries'));
    expect(find.text(_old), findsNothing);
    await _backgroundAndReturn(tester);
    await _pair(tester);
    history.loadGate!.complete(_rows);
    await tester.pumpAndSettle();
    expect(find.text('小佩本机历史'), findsNothing);
    expect(find.text(_old), findsNothing);
    expect(_feed(tester), isEmpty);
  });

  testWidgets('open history dialog is dismissed on background; clear rejects late save', (tester) async {
    final host = _OldHost();
    final history = _HistoryFixture();
    await _mount(tester, host, history);
    await _pair(tester);
    await _tap(tester, _btn('历史'));
    expect(find.text('小佩本机历史'), findsOneWidget);
    await _backgroundAndReturn(tester);
    expect(find.text('小佩本机历史'), findsNothing);
    expect(find.text(_old), findsNothing);
    await _pair(tester);
    history.saveGate = Completer<Object?>();
    await tester.enterText(_field('输入一句话'), _user);
    await tester.pumpAndSettle();
    await _tap(tester, find.byKey(LiquidGlassInputBar.sendButtonKey));
    expect(history.calls, contains('saveSuccessfulPair'));
    expect(_feed(tester), contains(_answer));
    await _tap(tester, _btn('清除历史'));
    await _tap(tester, find.widgetWithText(FilledButton, '清除历史'));
    expect(history.calls, contains('clear'));
    expect(_feed(tester), isEmpty);
    history.saveGate!.complete(true);
    await tester.pumpAndSettle();
    expect(_feed(tester), isEmpty);
    expect(find.text(_user), findsNothing);
    expect(find.text(_answer), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
