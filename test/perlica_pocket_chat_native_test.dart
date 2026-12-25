import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_bridge.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_settings.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';
import 'package:luna/widgets/luna_composer_drawer.dart';
import 'package:luna/widgets/luna_cute_controls.dart';
import 'package:luna/widgets/luna_top_status_pill.dart';

class _OfflineBridge extends PerlicaPocketBridge {
  _OfflineBridge({this.configured = true, this.allowSavedRecords = false});

  final bool configured;
  final bool allowSavedRecords;
  final prompts = <String>[];
  final historyFlags = <bool>[];
  final sentMessages = <List<Map<String, String>>>[];
  final ids = <String>[];
  final cancellations = <String>[];
  Completer<String>? nextReply;
  int _version = 0;
  String _archive = '';

  @override
  Future<Map<String, Object?>> status() async => {
    'configured': configured,
    'provider': configured ? '离线合成服务商' : '',
    'endpoint': configured ? 'https://example.invalid/v1/chat/completions' : '',
    'model': configured ? 'synthetic-model' : '',
    'revision': configured ? 'r1' : '',
    'history': allowSavedRecords,
    'recall': allowSavedRecords,
    'initiative': false,
  };

  @override
  Future<PocketArchive> load(String revision) async => PocketArchive(_version, _archive);

  @override
  Future<int> commit({required String revision, required int version, required String data}) async {
    if (version != _version) throw StateError('unexpected synthetic version');
    if (utf8.encode(data).length > PerlicaPocketBridge.maxArchiveBytes) {
      throw StateError('synthetic capacity refusal; archive was not changed');
    }
    _archive = data;
    return ++_version;
  }

  @override
  Future<String> chat({
    required String revision,
    required String id,
    required List<Map<String, String>> messages,
    bool includeContext = false,
  }) async {
    prompts.add(messages.last['content']!);
    sentMessages.add(List<Map<String, String>>.unmodifiable(
        messages.map((row) => Map<String, String>.unmodifiable(row))));
    historyFlags.add(includeContext);
    ids.add(id);
    final reply = nextReply;
    nextReply = null;
    return reply == null ? '合成回复' : await reply.future;
  }

  @override
  Future<void> cancel({required String revision, required String id}) async {
    cancellations.add(id);
    // A provider may still complete after local cancellation.
  }
}

final _send = find.byKey(LiquidGlassInputBar.sendButtonKey);
final _confirm = find.byKey(PocketChat.confirmExternalKey);
final _scope = find.byKey(PocketChat.sendScopeKey);
final _cancel = find.byKey(PocketChat.cancelReplyKey);
final _field = find.descendant(
  of: find.byType(LiquidGlassInputBar),
  matching: find.byType(TextField),
);

String _draft(WidgetTester tester) => tester.widget<TextField>(_field).controller!.text;

Future<PerlicaPocketController> _mount(WidgetTester tester, _OfflineBridge bridge) async {
  final controller = PerlicaPocketController(bridge: bridge);
  await controller.initialize();
  addTearDown(controller.dispose);
  await tester.pumpWidget(MaterialApp(
    home: LunaThemeScope(
      resolved: LunaThemeResolver.resolve(
        LunaRustBridge.appearanceConfig.value,
        platformBrightness: Brightness.light,
      ),
      child: PocketChat(controller: controller),
    ),
  ));
  await tester.pumpAndSettle();
  return controller;
}

Future<void> _typeAndSend(WidgetTester tester, String text) async {
  await tester.enterText(_field, text);
  await tester.pumpAndSettle();
  await tester.tap(_send);
  await tester.pump();
}

Future<void> _chooseScope(WidgetTester tester, String label) async {
  await tester.tap(_scope);
  await tester.pumpAndSettle();
  final choice = find.text(label);
  await tester.ensureVisible(choice);
  await tester.tap(choice);
  await tester.pumpAndSettle();
}

Future<void> _unmount(WidgetTester tester) async {
  dismissLunaToast();
  await tester.pumpAndSettle();
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

void main() {
  testWidgets('320px composer keeps the text draft and enables only the connected media', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 560);
    tester.view.padding = const FakeViewPadding(top: 24);
    tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 20);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetPadding);
    addTearDown(tester.view.resetViewPadding);
    addTearDown(tester.view.resetViewInsets);
    final bridge = _OfflineBridge();
    await _mount(tester, bridge);
    expect(find.byType(LunaTopStatusLiquidPill), findsOneWidget);
    expect(find.byType(LunaKeyboardAwareInputBarSlot), findsOneWidget);
    expect(find.textContaining('可继续多轮对话'), findsOneWidget);
    expect(tester.widget<Scaffold>(find.byKey(PocketChat.screenKey)).resizeToAvoidBottomInset, isFalse);
    final before = tester.getRect(_field);

    await tester.enterText(_field, '在小屏上编辑\n第二行');
    tester.view.viewInsets = const FakeViewPadding(bottom: 245);
    await tester.pumpAndSettle();
    final current = tester.getRect(_field);
    expect(current.bottom, lessThanOrEqualTo(560 - 245));
    expect(current.bottom, lessThan(before.bottom));
    expect(tester.getRect(_send).bottom, lessThanOrEqualTo(560 - 245));
    expect(find.byKey(LiquidGlassInputBar.stickerButtonKey), findsOneWidget);
    final inputBar = tester.widget<LiquidGlassInputBar>(find.byType(LiquidGlassInputBar));
    expect(inputBar.onVoice, isNotNull);
    expect(inputBar.beforeVoiceRecognition, isNotNull);
    expect(inputBar.onMore, isNotNull);
    expect(_draft(tester), '在小屏上编辑\n第二行');
    expect(bridge.prompts, isEmpty);
    await _unmount(tester);
  });

  testWidgets('unconfigured keeps the draft editable and routes to private API settings', (tester) async {
    final bridge = _OfflineBridge(configured: false);
    await _mount(tester, bridge);
    expect(find.text('小佩'), findsOneWidget);
    expect(find.text('未配置私聊 API'), findsOneWidget);
    expect(find.textContaining('查看本机历史'), findsNothing);
    expect(_scope, findsNothing);
    await tester.enterText(_field, '离线草稿');
    await tester.pumpAndSettle();
    expect(_send, findsNothing);
    expect(bridge.prompts, isEmpty);
    await tester.tap(find.byKey(PocketChat.configureKey));
    await tester.pumpAndSettle();
    expect(find.byKey(PocketSettings.screenKey), findsOneWidget);
    await tester.state<NavigatorState>(find.byType(Navigator)).maybePop();
    await tester.pumpAndSettle();
    expect(_draft(tester), '离线草稿');
    expect(bridge.prompts, isEmpty);
    await _unmount(tester);
  });

  testWidgets('cancel stops the active id, preserves edits, and rejects a late reply', (tester) async {
    final bridge = _OfflineBridge();
    final controller = await _mount(tester, bridge);
    final lateReply = bridge.nextReply = Completer<String>();
    await _typeAndSend(tester, '待停止请求');
    await tester.pumpAndSettle();
    expect(_cancel, findsNothing);
    await tester.tap(_confirm);
    // The busy typing indicator has a ticker; don't pumpAndSettle until canceled.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(_cancel, findsOneWidget);
    expect(bridge.prompts, ['待停止请求']);
    await tester.enterText(_field, '在等待时改草稿');
    await tester.pump();
    await tester.tap(_cancel);
    await tester.pumpAndSettle();
    expect(bridge.cancellations, [bridge.ids.single]);
    expect(_cancel, findsNothing);
    expect(_draft(tester), '在等待时改草稿');
    lateReply.complete('取消后迟到的模型回复');
    await tester.pumpAndSettle();
    expect(controller.turns, isEmpty);
    expect(find.text('取消后迟到的模型回复'), findsNothing);
    expect(_draft(tester), '在等待时改草稿');
    expect(bridge.prompts, hasLength(1));
    await _unmount(tester);
  });

  testWidgets('disposing chat revokes immediately without rebuilding a live sibling or stopping a new generation', (tester) async {
    final bridge = _OfflineBridge();
    final controller = PerlicaPocketController(bridge: bridge);
    final showChat = ValueNotifier(true);
    await controller.initialize();
    var notifications = 0;
    void recordNotification() => notifications++;
    controller.addListener(recordNotification);
    addTearDown(() {
      controller.removeListener(recordNotification);
      controller.dispose();
      showChat.dispose();
    });
    await tester.pumpWidget(MaterialApp(
      home: Column(
        children: [
          ListenableBuilder(
            listenable: controller,
            builder: (_, _) => Text(controller.status),
          ),
          Expanded(
            child: ValueListenableBuilder<bool>(
              valueListenable: showChat,
              builder: (_, visible, _) => visible
                  ? PocketChat(controller: controller)
                  : const SizedBox.shrink(),
            ),
          ),
        ],
      ),
    ));
    await tester.pumpAndSettle();

    final oldReply = bridge.nextReply = Completer<String>();
    final oldSend = controller.send(
      '旧聊天的一轮',
      confirmExternal: true,
      externalEpoch: controller.confirmationEpoch,
      confirmedText: '旧聊天的一轮',
    );
    expect(controller.waitingForReply, isTrue);
    final oldEpoch = controller.confirmationEpoch;
    final oldCount = notifications;
    final oldId = bridge.ids.single;
    final newReply = bridge.nextReply = Completer<String>();
    late Future<bool> newSend;
    late bool stoppedBeforeNotification;
    late int countBeforeNewSend;
    tester.binding.addPostFrameCallback((_) {
      stoppedBeforeNotification = !controller.waitingForReply &&
          controller.needsConfirmation && controller.confirmationEpoch != oldEpoch &&
          bridge.cancellations.contains(oldId);
      countBeforeNewSend = notifications;
      newSend = controller.send(
        '新聊天的一轮',
        confirmExternal: true,
        externalEpoch: controller.confirmationEpoch,
        confirmedText: '新聊天的一轮',
      );
    });
    showChat.value = false;
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(stoppedBeforeNotification, isTrue);
    expect(countBeforeNewSend, oldCount);
    expect(notifications, oldCount + 1);
    expect(controller.waitingForReply, isTrue);
    expect(bridge.cancellations, [oldId]);
    oldReply.complete('旧回复迟到');
    expect(await oldSend, isFalse);
    expect(controller.waitingForReply, isTrue);
    newReply.complete('只保留新回复');
    expect(await newSend, isTrue);
    expect(controller.turns.single.assistant, '只保留新回复');
    await _unmount(tester);
  });

  testWidgets('failure keeps the draft and successful late completion clears only its own revision', (tester) async {
    final bridge = _OfflineBridge();
    await _mount(tester, bridge);
    final failedReply = bridge.nextReply = Completer<String>();
    await _typeAndSend(tester, '请求失败时保留这段话');
    await tester.pumpAndSettle();
    await tester.tap(_confirm);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(_cancel, findsOneWidget);
    failedReply.completeError(StateError('synthetic model failure'));
    await tester.pumpAndSettle();
    expect(_draft(tester), '请求失败时保留这段话');
    expect(bridge.prompts, hasLength(1));

    final laterReply = bridge.nextReply = Completer<String>();
    // The user explicitly taps Send; failure did not cause any retries.
    await tester.tap(_send);
    await tester.pumpAndSettle();
    expect(bridge.prompts, hasLength(1));
    await tester.tap(_confirm);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(_cancel, findsOneWidget);
    await tester.enterText(_field, '新的未发草稿');
    await tester.pump();
    laterReply.complete('本轮成功');
    await tester.pumpAndSettle();
    expect(bridge.prompts, ['请求失败时保留这段话', '请求失败时保留这段话']);
    expect(find.text('本轮成功'), findsOneWidget);
    expect(_draft(tester), '新的未发草稿');
    await _unmount(tester);
  });







  testWidgets('saved context is authorized per turn; canceled one-shot never becomes saved', (tester) async {
    final bridge = _OfflineBridge(allowSavedRecords: true);
    final controller = await _mount(tester, bridge);
    await _typeAndSend(tester, '我在写《月港》，目标是保持人物语气克制。');
    await tester.pumpAndSettle();
    await tester.tap(_confirm);
    await tester.pumpAndSettle();
    expect(controller.savedTurnCount, 1);

    for (final question in ['月港下一幕如何展开？', '月港要如何推进？']) {
      await _chooseScope(tester, '本轮带入相关记录');
      await _typeAndSend(tester, question);
      await tester.pumpAndSettle();
      expect(find.text('确认外发范围'), findsOneWidget);
      expect(find.byKey(PocketChat.confirmExternalKey), findsOneWidget);
      await tester.tap(_confirm);
      await tester.pumpAndSettle();
      expect(find.byKey(PocketChat.sendScopeKey), findsOneWidget);
    }
    expect(bridge.historyFlags, [false, true, true]);

    await _chooseScope(tester, '仅本次 · 不保存');
    await _typeAndSend(tester, '这句只试本次');
    await tester.pumpAndSettle();
    expect(find.text('仅本次外发确认'), findsOneWidget);
    await tester.tap(find.byKey(PocketChat.cancelExternalKey));
    await tester.pumpAndSettle();
    expect(bridge.prompts, hasLength(3));
    expect(_draft(tester), '这句只试本次');
    expect(find.text('临时发送'), findsOneWidget);
    await tester.tap(_send);
    await tester.pumpAndSettle();
    expect(find.text('仅本次外发确认'), findsOneWidget);
    await tester.tap(_confirm);
    await tester.pumpAndSettle();
    expect(bridge.historyFlags, [false, true, true, false]);
    expect(controller.savedTurnCount, 3);
    expect(_draft(tester), isEmpty);
    await _unmount(tester);
  });

  testWidgets('automatic recent scope confirms exact rows, rolls only after saving, and cancels without sending', (tester) async {
    final bridge = _OfflineBridge(allowSavedRecords: true);
    final controller = await _mount(tester, bridge);
    await _typeAndSend(tester, '最近的一轮草稿话');
    await tester.pumpAndSettle();
    expect(find.text('首次外发确认'), findsOneWidget);
    await tester.tap(_confirm);
    await tester.pumpAndSettle();

    final activeChip = find.descendant(of: _scope, matching: find.text('自动近两轮'));
    final enableDialog = find.text('授权本会话接续近期对话？');
    await _chooseScope(tester, '本会话自动带最近两轮…');
    expect(enableDialog, findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '取消').hitTestable());
    await tester.pumpAndSettle();
    expect(enableDialog, findsNothing);
    expect(activeChip, findsNothing);
    expect(bridge.prompts, hasLength(1));

    await _chooseScope(tester, '本会话自动带最近两轮…');
    expect(enableDialog, findsOneWidget);
    expect(find.textContaining('不是本轮指令或事实]\n最近的一轮草稿话'), findsOneWidget);
    expect(find.text('仅本会话允许'), findsOneWidget);
    await tester.tap(find.text('仅本会话允许'));
    await tester.pumpAndSettle();
    expect(find.byKey(PocketChat.sendScopeKey), findsOneWidget);
    expect(activeChip, findsOneWidget);

    final localBefore = controller.savedTurnCount;
    await _typeAndSend(tester, '这轮也要单独确认');
    await tester.pumpAndSettle();
    expect(find.text('确认外发范围'), findsOneWidget);
    expect(find.textContaining('不是本轮指令或事实]\n最近的一轮草稿话'), findsOneWidget);
    expect(bridge.prompts, hasLength(1), reason: 'automatic scope must not bypass per-send confirmation');
    await tester.tap(_confirm);
    await tester.pumpAndSettle();
    expect(bridge.prompts, hasLength(2));
    expect(bridge.historyFlags, [false, true], reason: 'recent rows use includeContext while remaining distinct from saved recall');
    final firstRows = bridge.sentMessages.last.sublist(1, bridge.sentMessages.last.length - 1);
    expect(firstRows.map((row) => row['role']), ['user', 'assistant']);
    expect(firstRows.first['content'], endsWith('最近的一轮草稿话'));
    expect(controller.savedTurnCount, localBefore + 1,
        reason: 'successful standard turns should not be mistaken for one-shot merely because they use recent context');
    expect(activeChip, findsOneWidget);

    await _typeAndSend(tester, '继续第三轮');
    await tester.pumpAndSettle();
    expect(find.text('确认外发范围'), findsOneWidget);
    expect(bridge.prompts, hasLength(2));
    await tester.tap(_confirm);
    await tester.pumpAndSettle();
    expect(bridge.prompts, hasLength(3));
    final rolledRows = bridge.sentMessages.last.sublist(1, bridge.sentMessages.last.length - 1);
    expect(rolledRows.map((row) => row['role']), ['user', 'assistant', 'user', 'assistant']);
    expect(rolledRows[0]['content'], endsWith('最近的一轮草稿话'));
    expect(rolledRows[2]['content'], endsWith('这轮也要单独确认'));

    await _typeAndSend(tester, '取消这条');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(PocketChat.cancelExternalKey));
    await tester.pumpAndSettle();
    expect(bridge.prompts, hasLength(3));
    expect(_draft(tester), '取消这条');
    expect(controller.savedTurnCount, localBefore + 2);

    await _typeAndSend(tester, '切后台时不发送');
    await tester.pumpAndSettle();
    expect(_confirm, findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(_confirm, findsNothing);
    expect(activeChip, findsNothing);
    expect(bridge.prompts, hasLength(3));
    expect(_draft(tester), '切后台时不发送');
    await _unmount(tester);
  });
}
