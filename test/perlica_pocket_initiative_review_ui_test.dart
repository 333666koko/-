import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_bridge.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(PerlicaPocketBridge.channelName);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var configured = false;
  var history = false;
  var initiative = false;
  var revision = 0;
  var version = 0;
  var archive = '';
  final calls = <String>[];

  Map<String, Object?> state() => <String, Object?>{
        'configured': configured,
        'provider': configured ? 'local-test' : '',
        'endpoint': configured ? 'https://example.invalid/v1/chat/completions' : '',
        'model': configured ? 'offline-test-model' : '',
        'revision': 'r$revision',
        'history': history,
        'recall': false,
        'initiative': initiative,
      };

  setUp(() {
    configured = false;
    history = false;
    initiative = false;
    revision = 0;
    version = 0;
    archive = '';
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      final args = call.arguments as Map<Object?, Object?>? ?? const {};
      switch (call.method) {
        case 'status':
          return state();
        case 'configure':
          configured = true;
          revision++;
          return state();
        case 'preferences':
          history = args['history'] as bool;
          initiative = args['initiative'] as bool;
          revision++;
          return state();
        case 'load':
          return <String, Object?>{'version': version, 'data': archive};
        case 'commit':
          archive = args['data']! as String;
          version++;
          return <String, Object?>{'version': version};
        case 'chat':
          final id = args['id'];
          return <String, Object?>{'id': id, 'text': '本机测试回复'};
        default:
          throw MissingPluginException();
      }
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<PerlicaPocketController> controllerWithCandidate() async {
    final controller = PerlicaPocketController();
    await controller.initialize();
    await controller.configure(
      provider: 'local-test',
      endpoint: 'https://example.invalid/v1/chat/completions',
      model: 'offline-test-model',
      apiKey: 'not-real',
      consent: true,
    );
    await controller.setHistory(true);
    await controller.setInitiative(true);
    const text = '我在做《月港》项目，目标是核对下一步进度。';
    expect(
      await controller.send(
        text,
        confirmExternal: true,
        externalEpoch: controller.confirmationEpoch,
        confirmedText: text,
      ),
      isTrue,
    );
    return controller;
  }

  Widget host(PerlicaPocketController controller) => MaterialApp(
        home: LunaThemeScope(
          resolved: LunaThemeResolver.resolve(
            LunaRustBridge.appearanceConfig.value,
            platformBrightness: Brightness.light,
          ),
          child: PocketChat(controller: controller),
        ),
      );

  // Initiative has a finite foreground lifetime and the page's glass routes
  // animate for 320ms.  Avoid pumpAndSettle here: it can wait forever while a
  // live route schedules a frame.  These bounded pumps still exercise the
  // actual open/close interactions and complete each route animation.
  Future<void> pumpUi(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> pumpInitial(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> openInitiative(WidgetTester tester) async {
    await tester.tap(find.bySemanticsLabel('更多'));
    await pumpUi(tester);
    final action = find.text('查看主动建议');
    expect(action, findsOneWidget);
    final scrollable = find.ancestor(of: action, matching: find.byType(Scrollable)).first;
    await tester.scrollUntilVisible(action, 100, scrollable: scrollable, maxScrolls: 12);
    await tester.pump();
    await tester.tap(action);
    await pumpUi(tester);
  }

  testWidgets('shown candidate can reopen a local source review without model or write',
      (tester) async {
    final controller = await controllerWithCandidate();
    addTearDown(controller.dispose);
    await tester.pumpWidget(host(controller));
    await pumpInitial(tester);
    await openInitiative(tester);

    final reviewDialog = find.byType(Dialog);
    expect(find.descendant(of: reviewDialog, matching: find.text('固定本机建议（非模型生成）')), findsOneWidget);
    expect(find.descendant(of: reviewDialog, matching: find.textContaining('我在做《月港》项目')), findsOneWidget);
    expect(find.descendant(of: reviewDialog, matching: find.text('仅供你查看；未执行任何动作，未联网。')), findsOneWidget);
    expect(find.descendant(of: reviewDialog, matching: find.textContaining('来源ID')), findsNothing);
    expect(find.descendant(of: reviewDialog, matching: find.textContaining('sourceTurnId')), findsNothing);
    final before = List<String>.of(calls);
    await tester.tap(find.text('关闭'));
    await pumpUi(tester);

    // The same shown candidate remains reviewable; opening it is read-only.
    await openInitiative(tester);
    expect(find.descendant(of: find.byType(Dialog), matching: find.text('固定本机建议（非模型生成）')), findsOneWidget);
    expect(calls, before);
  });

  testWidgets('revocation and disabled initiative hide stale review text', (tester) async {
    final controller = await controllerWithCandidate();
    addTearDown(controller.dispose);
    await tester.pumpWidget(host(controller));
    await pumpInitial(tester);
    await openInitiative(tester);
    expect(find.descendant(of: find.byType(Dialog), matching: find.textContaining('我在做《月港》项目')), findsOneWidget);

    await controller.setInitiative(false);
    await pumpUi(tester);
    expect(find.descendant(of: find.byType(Dialog), matching: find.textContaining('我在做《月港》项目')), findsNothing);
    expect(find.descendant(of: find.byType(Dialog), matching: find.textContaining('暂无建议')), findsOneWidget);
    expect(find.descendant(of: find.byType(Dialog), matching: find.text('固定本机建议（非模型生成）')), findsNothing);

    // Re-enabling does not resurrect the invalidated visible body. A newly
    // opened card can only show a fresh, currently reviewable candidate.
    await controller.setInitiative(true);
    await pumpUi(tester);
    expect(find.descendant(of: find.byType(Dialog), matching: find.textContaining('我在做《月港》项目')), findsNothing);
    await tester.tap(find.text('关闭'));
    await pumpUi(tester);

    // A different, current source is allowed to produce a new candidate; the
    // exact revoked/disabled candidate above must not be resurrected.
    final oldId = controller.turns.single.id;
    await controller.withdraw(oldId);
    const next = '我在做《星港》项目，目标是核对下一步进度。';
    expect(
      await controller.send(
        next,
        confirmExternal: true,
        externalEpoch: controller.confirmationEpoch,
        confirmedText: next,
      ),
      isTrue,
    );
    await pumpUi(tester);
    await openInitiative(tester);
    expect(find.descendant(of: find.byType(Dialog), matching: find.textContaining('我在做《星港》项目')), findsOneWidget);
    expect(find.descendant(of: find.byType(Dialog), matching: find.textContaining('我在做《月港》项目')), findsNothing);
  });

  testWidgets('candidate can be placed into composer locally but is never auto-sent', (tester) async {
    final controller = await controllerWithCandidate();
    addTearDown(controller.dispose);
    await tester.pumpWidget(host(controller));
    await pumpInitial(tester);
    await openInitiative(tester);
    final beforeChats = calls.where((method) => method == 'chat').length;
    final place = find.text('放入复核问题（只在本地准备）');
    expect(find.descendant(of: find.byType(Dialog), matching: place), findsOneWidget);
    await tester.tap(place);
    await pumpUi(tester);
    expect(tester.widget<TextField>(find.descendant(
      of: find.byType(LiquidGlassInputBar), matching: find.byType(TextField),
    )).controller!.text, '请只根据这条已保存记录，帮我复核下一步是否仍适用：\n我在做《月港》项目，目标是核对下一步进度。');
    expect(calls.where((method) => method == 'chat').length, beforeChats);
    expect(controller.turns.length, 1);
  });
}
