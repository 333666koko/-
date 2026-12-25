// SPDX-License-Identifier: GPL-3.0-only
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/inbox_tile.dart';
import 'package:luna/perlica/perlica_initiative.dart';
import 'package:luna/perlica/perlica_screen.dart';
import 'package:luna/perlica/perlica_transport.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/luna_chat_feed.dart';
import 'package:luna/widgets/luna_page_route.dart';

const _key = 'WidgetOnlyPairingKey1234567890ABC';
const _readOnly = '正式小佩已连接。只读模式。联想已开启。';
const _writable = '正式小佩已连接。确认写入模式。联想已开启。';
const _listHeader = '可选目标与偏好（序号仅本次列表有效）：';
const _historyChannel = MethodChannel('com.luna.luna/perlica_history');
const _onceAnswer = ValueKey('perlica_once_answer');
const _phone = Size(360, 800);

class _MockTransport implements PerlicaTransport {
  _MockTransport(this.replies);

  final Map<String, String> replies;
  final probes = <String>[];
  final turns = <({String key, String text})>[];
  List<String> get sent => turns.map((turn) => turn.text).toList();

  @override
  Future<bool> probe(String key) async {
    probes.add(key);
    return key == _key;
  }

  @override
  Future<String> turn(String key, String text) async {
    turns.add((key: key, text: text));
    if (key != _key) throw StateError('Unexpected mock pairing key');
    return replies[text] ?? (throw StateError('Unexpected mock turn: $text'));
  }

  @override
  void abort() {}
}

List<MethodCall> _mockOptedInHistory() {
  final calls = <MethodCall>[];
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_historyChannel, (call) async {
    calls.add(call);
    return switch (call.method) {
      'getStatus' => {'enabled': true, 'consented': true, 'count': 0},
      'saveSuccessfulPair' => true,
      _ => throw MissingPluginException(),
    };
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_historyChannel, null));
  return calls;
}

Finder _field(String label) => find.byWidgetPredicate(
  (widget) => widget is TextField && widget.decoration?.labelText == label,
  description: 'TextField with label "$label"',
);

Finder _button(String label) => find.widgetWithText(TextButton, label);
Finder _filled(String label) => find.widgetWithText(FilledButton, label);
Finder _chip(String label) => find.widgetWithText(ChoiceChip, label);
Finder _inFeed(String text) =>
    find.descendant(of: find.byType(LunaChatFeed), matching: find.text(text));

Future<void> _reveal(WidgetTester tester, Finder target) async {
  if (target.evaluate().isEmpty) {
    // ListView does not mount sufficiently distant management cards yet.
    final managementScroll = find.descendant(
      of: find.byType(ListView),
      matching: find.byType(Scrollable),
    );
    expect(managementScroll, findsOneWidget, reason: 'Cannot locate $target');
    await tester.scrollUntilVisible(target, 180, scrollable: managementScroll);
    await tester.pumpAndSettle();
  }
  expect(target, findsOneWidget);
  if (target.hitTestable().evaluate().isEmpty) {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
  }
  expect(target.hitTestable(), findsOneWidget);
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await _reveal(tester, target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _enter(WidgetTester tester, String label, String text) async {
  final field = _field(label);
  await _reveal(tester, field);
  await tester.enterText(field, text);
  await tester.pumpAndSettle();
}

Future<void> _openAndPair(
  WidgetTester tester,
  _MockTransport transport, {
  Size size = _phone,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final epoch = tester.binding.clock.now();
  await tester.pumpWidget(
    MaterialApp(
      theme: buildLunaTheme(),
      home: Scaffold(
        body: Builder(
          builder: (context) => PerlicaInboxTile(
            key: PerlicaInboxTile.tileKey,
            onTap: () => Navigator.of(context).push<void>(
              LunaGlassPageRoute<void>(
                builder: (_) => PerlicaScreen(
                  transport: transport,
                  elapsed: () => tester.binding.clock.now().difference(epoch),
                ),
              ),
            ),
            ink: Colors.white,
            accent: Colors.tealAccent,
            isLight: false,
            showDivider: false,
          ),
        ),
      ),
    ),
  );
  await _tap(tester, find.byKey(PerlicaInboxTile.tileKey));
  expect(find.byKey(PerlicaScreen.screenKey), findsOneWidget);
  expect(find.text('尚未连接'), findsOneWidget);
  await _enter(tester, '临时口令', _key);
  await _tap(tester, _filled('探测本机入口'));
  expect(transport.probes, [_key]);
  expect(transport.sent, isEmpty);
  await _tap(tester, _filled('刷新状态'));
  expect(transport.sent, ['状态']);
  expect(find.text('确认正式模式'), findsOneWidget);
  expect(_field('输入一句话'), findsNothing);
  await _tap(tester, _filled('本人确认进入'));
  expect(find.text('在这里开始'), findsOneWidget);
}

bool _isNight(DateTime local) => local.hour >= 22 || local.hour < 7;

void main() {
  testWidgets('普通短聊写入已授权历史，仅本次不进会话或历史（360×800）', (tester) async {
    const ordinary = '今天想散步';
    const ordinaryReply = '走一小圈也很好。';
    const ephemeral = '明天想看云';
    const ephemeralReply = '挑个开阔地方吧。';
    final history = _mockOptedInHistory();
    final transport = _MockTransport({
      '状态': _readOnly,
      ordinary: ordinaryReply,
      '仅本次：$ephemeral': ephemeralReply,
    });
    await _openAndPair(tester, transport);
    expect(find.text('正式 · 只读 · 联想开启'), findsOneWidget);

    await _enter(tester, '输入一句话', ordinary);
    await _tap(tester, _button('发送'));
    expect(_inFeed(ordinary), findsOneWidget);
    expect(_inFeed(ordinaryReply), findsOneWidget);

    await _tap(tester, _chip('仅本次'));
    expect(tester.widget<ChoiceChip>(_chip('仅本次')).selected, isTrue);
    await _enter(tester, '输入一句话', ephemeral);
    await _tap(tester, _button('发送'));
    expect(tester.widget<Text>(find.byKey(_onceAnswer)).data, ephemeralReply);
    expect(_inFeed(ephemeral), findsNothing);
    expect(_inFeed(ephemeralReply), findsNothing);
    expect(transport.sent, ['状态', ordinary, '仅本次：$ephemeral']);

    await _tap(tester, _chip('短聊'));
    expect(find.byKey(_onceAnswer), findsNothing);
    expect(_inFeed(ordinaryReply), findsOneWidget);
    expect(history.map((call) => call.method), [
      'getStatus',
      'saveSuccessfulPair',
    ]);
    final saved = history.last.arguments as Map<Object?, Object?>;
    expect(saved['userText'], ordinary);
    expect(saved['assistantText'], ordinaryReply);
    expect(saved['ordinaryText'], isTrue);
    expect(saved['resultKnown'], isTrue);
    expect(saved['isEphemeral'], isFalse);
    await _tap(tester, _button('返回'));
    expect(find.byKey(PerlicaInboxTile.tileKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('本人授权后新建目标，六位码确认后只读并可从管理返回（360×800）', (tester) async {
    const title = '步行练习';
    const body = '每周走三次';
    const code = '482603';
    const summary = '新增目标「$title」：$body';
    const acknowledged = '已确认修改。此连接已转为只读；请发送「列表」取得新序号。';
    final history = _mockOptedInHistory();
    final transport = _MockTransport({
      '状态': _writable,
      '列表': '没有可选的目标或偏好。',
      '记目标 $title｜$body': '$summary\n尚未写入。120 秒内发送「确认 $code」，或发送「取消」。',
      '确认 $code': acknowledged,
      '查看 1': '[目标] $title\n$body',
    });
    await _openAndPair(tester, transport);
    expect(find.text('正式 · 需确认写入 · 联想开启'), findsOneWidget);
    await _tap(tester, _button('管理'));
    await _tap(tester, _button('新目标'));
    await _enter(tester, '主题｜内容', '$title｜$body');
    await _tap(tester, _filled('发送并预览'));
    expect(find.text('本次预览 · 尚未写入'), findsOneWidget);
    expect(find.text(summary), findsOneWidget);
    expect(find.text('一次性确认码：$code（最多 120 秒）'), findsOneWidget);
    expect(transport.sent, ['状态', '列表', '记目标 $title｜$body']);

    await _enter(tester, '手动输入六位码', '000000');
    await _tap(tester, _button('确认此预览'));
    expect(transport.sent, ['状态', '列表', '记目标 $title｜$body']);
    expect(find.text('本次预览 · 尚未写入'), findsOneWidget);

    await _enter(tester, '手动输入六位码', code);
    await _tap(tester, _button('确认此预览'));
    expect(_field('手动输入六位码'), findsNothing);
    expect(find.text('正式 · 只读 · 联想开启'), findsOneWidget);
    transport.replies['列表'] = '$_listHeader\n1. [目标] $title';
    await _tap(tester, _button('管理'));
    expect(_button('新目标'), findsNothing);
    expect(_button('新偏好'), findsNothing);
    final goal = _chip('1. 目标 · $title');
    await _tap(tester, goal);
    expect(tester.widget<ChoiceChip>(goal).selected, isTrue);
    expect(_button('更正'), findsNothing);
    await _tap(tester, _button('查看所选'));
    expect(find.text('目标 · $title\n$body'), findsOneWidget);
    await _tap(tester, _button('返回聊天'));
    expect(find.text('在这里开始'), findsOneWidget);
    expect(find.text('目标 · $title\n$body'), findsNothing);
    expect(transport.sent, [
      '状态',
      '列表',
      '记目标 $title｜$body',
      '确认 $code',
      '列表',
      '查看 1',
    ]);
    expect(history.map((call) => call.method), ['getStatus']);
    await _tap(tester, _button('返回'));
    expect(find.byKey(PerlicaInboxTile.tileKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final scenario in [
    (
      size: _phone,
      mode: PerlicaInitiativeMode.chat,
      option: '温和开场',
      label: '小佩主动 · 试验',
      answer: '今天想从哪一小步开始？',
    ),
    (
      size: const Size(390, 844),
      mode: PerlicaInitiativeMode.organize,
      option: '反思建议',
      label: '未保存的想法',
      answer: '建议先走一小圈，暂时不必追求次数。',
    ),
  ]) {
    testWidgets('主动试验：${scenario.option}，前台空闲 15 秒才可出未保存结果', (tester) async {
      final history = _mockOptedInHistory();
      final wire =
          '接着 2 ${PerlicaInitiativeController.promptFor(scenario.mode)}';
      final transport = _MockTransport({
        '状态': _readOnly,
        '列表': '$_listHeader\n1. [偏好] 简短回答\n2. [目标] 步行练习',
        wire: scenario.answer,
      });
      await _openAndPair(tester, transport, size: scenario.size);
      await _tap(tester, _button('管理'));
      final goal = _chip('2. 目标 · 步行练习');
      await _tap(tester, goal);
      expect(tester.widget<ChoiceChip>(goal).selected, isTrue);
      expect(transport.sent, ['状态', '列表']);
      await _tap(tester, _button('主动试验'));
      expect(find.text('主动试验 · 前台一次'), findsOneWidget);
      await _tap(tester, find.widgetWithText(ListTile, scenario.option));

      final beforeArm = DateTime.now();
      await _tap(tester, _button('15 秒'));
      final afterArm = DateTime.now();
      final refused = find.text('本轮试验未启动，可继续正常聊天。');
      if (refused.evaluate().isNotEmpty) {
        // The page uses the host's real local hour, not the widget test clock.
        expect(_isNight(beforeArm) || _isNight(afterArm), isTrue);
        await tester.pump(const Duration(seconds: 16));
        expect(transport.sent, ['状态', '列表']);
        expect(find.byKey(_onceAnswer), findsNothing);
      } else {
        expect(find.text('已启动一次性前台主动试验；任何活动会取消。'), findsOneWidget);
        await tester.pump(const Duration(seconds: 14));
        expect(transport.sent, ['状态', '列表']);
        expect(find.byKey(_onceAnswer), findsNothing);

        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        if (_isNight(DateTime.now()) && transport.sent.length == 2) {
          expect(find.text('主动试验已停止。'), findsOneWidget);
          expect(find.byKey(_onceAnswer), findsNothing);
        } else {
          expect(transport.sent, ['状态', '列表', wire]);
          expect(find.text('主动试验 · 未保存'), findsOneWidget);
          expect(
            tester.widget<Text>(find.byKey(_onceAnswer)).data,
            '来源：接着 2（本次列表）\n${scenario.label}\n${scenario.answer}',
          );
          await tester.pump(const Duration(seconds: 15));
          expect(transport.sent, ['状态', '列表', wire]);
        }
      }
      await _tap(tester, _button('返回聊天'));
      expect(find.byKey(_onceAnswer), findsNothing);
      expect(find.text('在这里开始'), findsOneWidget);
      expect(history.map((call) => call.method), ['getStatus']);
      await _tap(tester, _button('返回'));
      expect(find.byKey(PerlicaInboxTile.tileKey), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
