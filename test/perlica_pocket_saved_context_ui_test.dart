import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_bridge.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';

const _channel = MethodChannel(PerlicaPocketBridge.channelName);

class _SavedContextBridge {
  _SavedContextBridge(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, handle);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null));
  }

  final calls = <List<Map<String, String>>>[];
  final contextFlags = <bool>[];
  String archive = '';
  int version = 0;
  bool history = true;
  bool recall = true;
  String revision = 'r1';
  Map<String, Object?> status() => {
    'configured': true, 'provider': '合成服务商',
    'endpoint': 'https://example.invalid/chat', 'model': 'synthetic-ui-model',
    'revision': revision, 'history': history, 'recall': recall, 'initiative': false,
  };

  Future<Object?> handle(MethodCall call) async {
    final args = call.arguments as Map?;
    switch (call.method) {
      case 'status': return status();
      case 'load': return {'version': version, 'data': archive};
      case 'commit':
        expect(args!['version'], version);
        archive = args['data'] as String;
        return {'version': ++version};
      case 'preferences':
        revision = 'r2';
        history = args!['history'] as bool;
        recall = args['recall'] as bool;
        return status();
      case 'chat':
        expect(args!['revision'], revision);
        expect(args['consent'], isTrue);
        final messages = args['messages'] as List;
        calls.add(messages.map((row) => Map<String, String>.from(row as Map)).toList());
        contextFlags.add(args['includeContext'] as bool);
        return {'id': args['id'], 'text': '合成回复'};
      case 'cancel': return null;
      default: throw StateError('unexpected synthetic method ${call.method}');
    }
  }
}

final _send = find.byKey(LiquidGlassInputBar.sendButtonKey);
final _confirm = find.byKey(PocketChat.confirmExternalKey);
final _field = find.descendant(of: find.byType(LiquidGlassInputBar), matching: find.byType(TextField));
String _draft(WidgetTester tester) => tester.widget<TextField>(_field).controller!.text;

Future<PerlicaPocketController> _mount(WidgetTester tester, _SavedContextBridge bridge) async {
  final controller = PerlicaPocketController();
  await controller.initialize();
  addTearDown(controller.dispose);
  await tester.pumpWidget(MaterialApp(home: LunaThemeScope(
    resolved: LunaThemeResolver.resolve(LunaRustBridge.appearanceConfig.value,
      platformBrightness: Brightness.light),
    child: PocketChat(controller: controller),
  )));
  await tester.pumpAndSettle();
  return controller;
}

Future<void> _seedAndSelect(WidgetTester tester, _SavedContextBridge bridge) async {
  await tester.enterText(_field, '我在写《月港》，人物语气要克制，灯塔是关键场景。');
  await tester.pumpAndSettle();
  await tester.tap(_send);
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(PocketChat.confirmExternalKey));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(PocketChat.sendScopeKey));
  await tester.pumpAndSettle();
  await tester.ensureVisible(find.text('本轮带入相关记录'));
  await tester.tap(find.text('本轮带入相关记录'));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('preview discloses exact rows, current text and endpoint/model; cancel preserves draft', (tester) async {
    final bridge = _SavedContextBridge(tester);
    final controller = await _mount(tester, bridge);
    await _seedAndSelect(tester, bridge);
    const current = '月港下一幕怎么写？';
    await tester.enterText(_field, current);
    await tester.pumpAndSettle();
    final preview = controller.savedContextPreview(current)!;
    await tester.tap(_send);
    await tester.pumpAndSettle();
    expect(find.textContaining('合成服务商'), findsOneWidget);
    expect(find.textContaining('synthetic-ui-model'), findsOneWidget);
    expect(find.textContaining('https://example.invalid/chat'), findsOneWidget);
    expect(find.descendant(of: find.byType(Dialog), matching: find.text(current)), findsOneWidget);
    for (final (index, row) in preview.rows.indexed) {
      expect(find.descendant(of: find.byType(Dialog), matching: find.text(row['text']!)), findsOneWidget);
      expect(find.text('记录 ${index + 1} · ${row['role']}'), findsOneWidget);
    }
    await tester.tap(find.byKey(PocketChat.cancelExternalKey));
    await tester.pumpAndSettle();
    expect(bridge.calls, hasLength(1));
    expect(_draft(tester), current);
  });

  testWidgets('confirm sends only the exact shown context rows and exact current text', (tester) async {
    final bridge = _SavedContextBridge(tester);
    final controller = await _mount(tester, bridge);
    await _seedAndSelect(tester, bridge);
    const current = '月港灯塔场景继续';
    await tester.enterText(_field, current);
    await tester.pumpAndSettle();
    final preview = controller.savedContextPreview(current)!;
    await tester.tap(_send);
    await tester.pumpAndSettle();
    await tester.tap(_confirm);
    await tester.pumpAndSettle();
    expect(bridge.calls, hasLength(2));
    expect(bridge.contextFlags, [false, true]);
    final sent = bridge.calls.last;
    expect(sent.last, {'role': 'user', 'content': current});
    expect(sent.skip(1).take(sent.length - 2).map((row) => {'role': row['role']!, 'text': row['content']!}).toList(),
      preview.rows);
    expect(_draft(tester), isEmpty);
  });

  testWidgets('empty preview refuses send and leaves the selected draft unchanged', (tester) async {
    final bridge = _SavedContextBridge(tester);
    await _mount(tester, bridge);
    await _seedAndSelect(tester, bridge);
    const current = '不要回看以前。';
    await tester.enterText(_field, current);
    await tester.pumpAndSettle();
    await tester.tap(_send);
    await tester.pumpAndSettle();
    expect(find.byKey(PocketChat.confirmExternalKey), findsNothing);
    expect(bridge.calls, hasLength(1));
    expect(_draft(tester), current);
  });

  testWidgets('changed history or withdrawn recall while dialog open fails closed', (tester) async {
    final bridge = _SavedContextBridge(tester);
    final controller = await _mount(tester, bridge);
    await _seedAndSelect(tester, bridge);
    const current = '月港再次核验';
    await tester.enterText(_field, current);
    await tester.pumpAndSettle();
    await tester.tap(_send);
    await tester.pumpAndSettle();
    // Turning off recall synchronously invalidates the consent surface.
    bridge.recall = false;
    await controller.setRecall(false);
    await tester.pumpAndSettle();
    expect(find.byKey(PocketChat.confirmExternalKey), findsNothing);
    expect(bridge.calls, hasLength(1));
    expect(_draft(tester), current);
  });
}
