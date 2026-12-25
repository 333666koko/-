import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_bridge.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';

class _PocketChatBridge extends PerlicaPocketBridge {
  _PocketChatBridge();
  bool configured = false;
  int chatCalls = 0;
  Completer<Map<Object?, Object?>>? pending;

  Map<String, Object?> get _state => <String, Object?>{
        'configured': configured,
        'provider': configured ? '测试服务商' : '',
        'endpoint': configured ? 'https://example.invalid/v1/chat/completions' : '',
        'model': configured ? '测试模型' : '',
        'revision': configured ? 'r1' : '',
        'history': false,
        'recall': false,
        'initiative': false,
      };

  @override
  Future<Map<String, Object?>> status() async => _state;

  @override
  Future<Map<String, Object?>> configure({
    required String provider,
    required String endpoint,
    required String model,
    required String apiKey,
    required String revision,
  }) async {
    configured = true;
    return _state;
  }

  @override
  Future<String> chat({
    required String revision,
    required String id,
    required List<Map<String, String>> messages,
    bool includeContext = false,
  }) async {
    chatCalls++;
    final wait = pending;
    if (wait != null) {
      final result = await wait.future;
      return result['text']! as String;
    }
    return '已收到';
  }

  @override
  Future<void> cancel({required String revision, required String id}) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('unconfigured Pocket chat stays offline', (tester) async {
    final bridge = _PocketChatBridge();
    final controller = PerlicaPocketController(bridge: bridge);
    await controller.initialize();
    await tester.pumpWidget(
      MaterialApp(
        home: LunaThemeScope(
          resolved: LunaThemeResolver.resolve(
            LunaRustBridge.appearanceConfig.value,
            platformBrightness: Brightness.light,
          ),
          child: PocketChat(controller: controller),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(PocketChat.screenKey), findsOneWidget);
    expect(find.byKey(PocketChat.configureKey), findsOneWidget);
    expect(find.text('未配置私聊 API'), findsOneWidget);
    expect(find.textContaining('查看本机历史'), findsNothing);
    await tester.enterText(find.byType(TextField), '离线草稿不会发出');
    await tester.pump();
    expect(find.byKey(LiquidGlassInputBar.sendButtonKey), findsNothing);
    expect(find.byKey(PocketChat.confirmExternalKey), findsNothing);
    expect(bridge.chatCalls, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });

  testWidgets('first external confirmation cancel then allow sends once',
      (tester) async {
    final bridge = _PocketChatBridge();
    final controller = PerlicaPocketController(bridge: bridge);
    await controller.initialize();
    await controller.configure(
      provider: '测试服务商',
      endpoint: 'https://example.invalid/v1/chat/completions',
      model: '测试模型',
      apiKey: 'not-a-real-key',
      consent: true,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: LunaThemeScope(
          resolved: LunaThemeResolver.resolve(
            LunaRustBridge.appearanceConfig.value,
            platformBrightness: Brightness.light,
          ),
          child: PocketChat(controller: controller),
        ),
      ),
    );
    await tester.pump();
    final field = find.byType(TextField).first;
    await tester.enterText(field, '你好');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byKey(LiquidGlassInputBar.sendButtonKey), findsOneWidget);
    await tester.ensureVisible(find.byKey(LiquidGlassInputBar.sendButtonKey));
    await tester.tap(find.byKey(LiquidGlassInputBar.sendButtonKey));
    await tester.pumpAndSettle();
    expect(find.text('首次外发确认'), findsOneWidget);
    expect(find.byKey(PocketChat.cancelExternalKey), findsOneWidget);
    await tester.tap(find.byKey(PocketChat.cancelExternalKey));
    await tester.pumpAndSettle();
    expect(bridge.chatCalls, 0);

    await tester.pump();
    expect(find.byKey(LiquidGlassInputBar.sendButtonKey), findsOneWidget);
    await tester.ensureVisible(find.byKey(LiquidGlassInputBar.sendButtonKey));
    await tester.tap(find.byKey(LiquidGlassInputBar.sendButtonKey));
    await tester.pumpAndSettle();
    expect(find.byKey(PocketChat.confirmExternalKey), findsOneWidget);
    await tester.tap(find.byKey(PocketChat.confirmExternalKey));
    await tester.pumpAndSettle();
    expect(bridge.chatCalls, 1);
    expect(find.text('已收到'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });
}
