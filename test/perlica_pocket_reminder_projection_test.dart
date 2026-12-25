import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_bridge.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';

const _reminderChannel = MethodChannel('com.luna.luna/perlica_local_reminder');
const _pocketChannel = MethodChannel(PerlicaPocketBridge.channelName);
const _id = 'c25f74e7-e429-47c7-8a82-79de22234ebf';
const _dueAtMs = 1797043200000;
const _deliveredAtMs = _dueAtMs + 5000;
const _fixedText = '如果方便，喝口水吧。';

Map<String, Object?> _reminderReply({
  required String state,
  Object? item,
}) => {
  'schemaVersion': 1,
  'state': state,
  'dueAtMs': state == 'disabled' ? null : _dueAtMs,
  'template': state == 'disabled' ? null : 'water',
  'notify': false,
  'item': item,
  'reason': null,
  'notificationAvailable': false,
  'nextAllowedAtMs': null,
};

Map<String, Object?> _deliveredItem({
  String id = _id,
  String text = _fixedText,
  String source = 'local_reminder',
  int deliveredAtMs = _deliveredAtMs,
}) => {
  'id': id,
  'template': 'water',
  'text': text,
  'source': source,
  'deliveredAtMs': deliveredAtMs,
};

class _SyntheticPocketBridge extends PerlicaPocketBridge {
  final providerRequests = <List<Map<String, String>>>[];

  @override
  Future<Map<String, Object?>> status() async => {
    'configured': true,
    'provider': '合成测试服务',
    'endpoint': 'https://example.invalid/v1/chat/completions',
    'model': 'synthetic-model',
    'revision': 'synthetic-r1',
    'history': false,
    'recall': false,
    'initiative': false,
  };

  @override
  Future<PocketArchive> load(String revision) async => const PocketArchive(0, '');

  @override
  Future<int> commit({required String revision, required int version, required String data}) async =>
      throw StateError('reminder projection must not write the Pocket archive');

  @override
  Future<String> chat({
    required String revision,
    required String id,
    required List<Map<String, String>> messages,
    bool includeContext = false,
  }) async {
    providerRequests.add(messages.map((message) => Map<String, String>.of(message)).toList());
    return '合成回复';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  testWidgets('latest PocketChat shows a read-only fixed local reminder projection', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final reminderCalls = <String>[];
    final bridge = _SyntheticPocketBridge();
    messenger.setMockMethodCallHandler(_pocketChannel, (call) async =>
        fail('unexpected Pocket channel call ${call.method}'));
    messenger.setMockMethodCallHandler(_reminderChannel, (call) async {
      reminderCalls.add(call.method);
      expect(call.method, 'status');
      expect(call.arguments, isNull);
      return _reminderReply(state: 'delivered', item: _deliveredItem());
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(_pocketChannel, null);
      messenger.setMockMethodCallHandler(_reminderChannel, null);
    });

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

    final displayed = '〔本机提醒 · 非模型生成〕$_fixedText';
    expect(find.text(displayed), findsOneWidget);
    expect(controller.turns, isEmpty);
    expect(bridge.providerRequests, isEmpty);
    expect(reminderCalls, ['status']);

    // A same-ID status reread is idempotent in the rendered feed and remains
    // a read-only status query; it does not call arm, dismiss or disable.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.text(displayed), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text(displayed), findsOneWidget);
    expect(find.text(displayed), findsNWidgets(1));
    expect(reminderCalls, ['status', 'status']);
    expect(controller.turns, isEmpty);
    expect(bridge.providerRequests, isEmpty);

    // Sending an ordinary, newly confirmed message sees only that message;
    // the reminder is not in the model input or durable turns.
    final field = find.descendant(
      of: find.byType(LiquidGlassInputBar),
      matching: find.byType(TextField),
    );
    await tester.enterText(field, '只发送这一句');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(LiquidGlassInputBar.sendButtonKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(PocketChat.confirmExternalKey));
    await tester.pumpAndSettle();
    expect(bridge.providerRequests, hasLength(1));
    expect(bridge.providerRequests.single.last['content'], '只发送这一句');
    expect(bridge.providerRequests.single.join('\n'), isNot(contains(_fixedText)));
    expect(controller.turns, hasLength(1));
    expect(controller.turns.single.user, '只发送这一句');
    expect(controller.turns.single.assistant, '合成回复');
    // Coming back from the explicit message confirmation reads current local
    // state again. That must remain a read, never arm or dismiss anything.
    expect(reminderCalls, ['status', 'status', 'status']);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('same-route reminder refresh retains the last confirmed row only as unknown', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 560);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final calls = <String>[];
    final bridge = _SyntheticPocketBridge();
    final navigator = GlobalKey<NavigatorState>();
    final delivered = _reminderReply(state: 'delivered', item: _deliveredItem());
    Future<Object?> storageError() async =>
        throw PlatformException(code: 'storage_error');
    Future<Object?> Function() read = () async => delivered;
    messenger.setMockMethodCallHandler(_pocketChannel, (call) async =>
        fail('unexpected Pocket channel call ${call.method}'));
    messenger.setMockMethodCallHandler(_reminderChannel, (call) async {
      calls.add(call.method);
      expect(call.method, 'status');
      expect(call.arguments, isNull);
      return read();
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(_pocketChannel, null);
      messenger.setMockMethodCallHandler(_reminderChannel, null);
    });

    final controller = PerlicaPocketController(bridge: bridge);
    await controller.initialize();
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigator,
      home: LunaThemeScope(
        resolved: LunaThemeResolver.resolve(
          LunaRustBridge.appearanceConfig.value,
          platformBrightness: Brightness.light,
        ),
        child: PocketChat(controller: controller),
      ),
    ));
    await tester.pumpAndSettle();

    final refresh = find.byKey(PocketChat.refreshReminderKey);
    const confirmed = '〔本机提醒 · 非模型生成〕$_fixedText';
    const unknown = '$confirmed\n〔状态未确认；保留上次显示，不会补发或重试〕';
    expect(calls, ['status']);
    expect(find.text(confirmed), findsOneWidget);
    expect(refresh, findsOneWidget);

    final pendingRead = Completer<Object?>();
    read = () => pendingRead.future;
    await tester.tap(refresh);
    await tester.pump();
    expect(calls, ['status', 'status']);
    await tester.tap(refresh);
    await tester.pump();
    expect(calls, ['status', 'status'], reason: 'repeat taps do not queue reads');
    pendingRead.completeError(PlatformException(code: 'storage_error'));
    await tester.pumpAndSettle();
    expect(find.text(confirmed), findsNothing);
    expect(find.text(unknown), findsOneWidget);
    expect(calls, ['status', 'status']);
    await tester.pump(const Duration(minutes: 5));
    expect(find.text(unknown), findsOneWidget);
    expect(calls, ['status', 'status']);

    // A valid read of the same projection clears the unknown warning in place.
    read = () async => delivered;
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(find.text(confirmed), findsOneWidget);
    expect(find.text(unknown), findsNothing);
    expect(calls, List.filled(3, 'status'));

    read = storageError;
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(find.text(unknown), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.textContaining('非模型生成'), findsNothing);
    expect(refresh, findsNothing);
    expect(calls, List.filled(4, 'status'));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.textContaining('非模型生成'), findsNothing);
    expect(refresh, findsNothing);
    expect(calls, List.filled(5, 'status'));

    // A later page visit can load a new confirmed projection. Leaving that
    // page again must discard it, including when the return read fails.
    void coverChat() {
      unawaited(navigator.currentState!.push<void>(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('另一页')),
      )));
    }

    coverChat();
    await tester.pumpAndSettle();
    read = () async => delivered;
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.text(confirmed), findsOneWidget);
    expect(calls, List.filled(6, 'status'));

    coverChat();
    await tester.pumpAndSettle();
    expect(find.text('另一页'), findsOneWidget);
    expect(find.text(confirmed, skipOffstage: false), findsNothing);
    expect(calls, List.filled(6, 'status'));
    read = storageError;
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.textContaining('非模型生成'), findsNothing);
    expect(refresh, findsNothing);
    expect(calls, List.filled(7, 'status'));
    expect(controller.turns, isEmpty);
    expect(bridge.providerRequests, isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('rejects old-template and external-body records, and drops stale background read', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final reply = Completer<Object?>();
    Object? nextReply = reply.future;
    final calls = <String>[];
    final bridge = _SyntheticPocketBridge();
    messenger.setMockMethodCallHandler(_pocketChannel, (call) async =>
        fail('unexpected Pocket channel call ${call.method}'));
    messenger.setMockMethodCallHandler(_reminderChannel, (call) async {
      calls.add(call.method);
      expect(call.method, 'status');
      return nextReply;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(_pocketChannel, null);
      messenger.setMockMethodCallHandler(_reminderChannel, null);
    });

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
    await tester.pump();
    expect(calls, ['status']);

    // Backgrounding invalidates the in-flight read. Its late valid delivery
    // must not leak back into a hidden route.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    reply.complete(_reminderReply(state: 'delivered', item: _deliveredItem()));
    await tester.pumpAndSettle();
    expect(find.textContaining('非模型生成'), findsNothing);
    expect(controller.turns, isEmpty);
    expect(bridge.providerRequests, isEmpty);

    // Recreate the current route with invalid payloads. The strict protocol
    // rejects prior/unknown templates and caller-provided text rather than
    // projecting either as a reminder message.
    for (final invalid in [
      _deliveredItem()..['template'] = 'old_reminder',
      _deliveredItem()..['text'] = '来自外部的任意 body',
      _deliveredItem()..['source'] = 'model_reply',
    ]) {
      // Each fresh visible-route read receives this synthetic invalid payload.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      nextReply = _reminderReply(state: 'delivered', item: invalid);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(calls.last, 'status');
      await tester.pumpAndSettle();
      expect(find.textContaining('非模型生成'), findsNothing);
      expect(controller.turns, isEmpty);
      expect(bridge.providerRequests, isEmpty);
    }
  });
}
