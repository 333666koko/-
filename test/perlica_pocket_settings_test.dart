import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_settings.dart';

class _FakePocketController extends PerlicaPocketController {
  @override
  bool ready = false;
  @override
  bool busy = false;
  @override
  bool configured = false;
  @override
  bool historyEnabled = false;
  @override
  bool recallEnabled = false;
  @override
  bool initiativeEnabled = false;
  @override
  bool needsConfirmation = true;
  @override
  String provider = '';
  @override
  String endpoint = '';
  @override
  String model = '';
  @override
  String status = '未配置';
  @override
  List<PocketTurn> turns = <PocketTurn>[];
  @override
  int get savedTurnCount => turns.length;

  int configureCalls = 0;
  int clearCalls = 0;
  String? receivedKey;
  bool? receivedConsent;

  @override
  Future<void> configure({
    required String provider,
    required String endpoint,
    required String model,
    required String apiKey,
    required bool consent,
  }) async {
    configureCalls++;
    this.provider = provider;
    this.endpoint = endpoint;
    this.model = model;
    receivedKey = apiKey;
    receivedConsent = consent;
    configured = true;
    status = '已配置';
    notifyListeners();
  }

  @override
  Future<void> disconnect() async {
    configured = false;
    ready = false;
    provider = '';
    endpoint = '';
    model = '';
    status = '未配置';
    notifyListeners();
  }

  @override
  Future<void> setHistory(bool enabled) async {
    historyEnabled = enabled;
    notifyListeners();
  }

  @override
  Future<void> setRecall(bool enabled) async {
    recallEnabled = enabled;
    notifyListeners();
  }

  @override
  Future<void> setInitiative(bool enabled) async {
    initiativeEnabled = enabled;
    notifyListeners();
  }

  @override
  Future<void> clearHistory() async {
    clearCalls++;
    turns = <PocketTurn>[];
    notifyListeners();
  }

  @override
  Future<void> withdraw(String id) async {}

  @override
  Future<void> newTopic() async {}

  @override
  Future<void> stop({bool deferNotification = false}) async {}
}

void main() {
  Future<void> pumpSettings(
    WidgetTester tester,
    _FakePocketController controller,
  ) async {
    await tester.pumpWidget(
      MaterialApp(home: PocketSettings(controller: controller)),
    );
  }

  Future<void> reveal(WidgetTester tester, Key key) async {
    final target = find.byKey(key);
    if (target.evaluate().isEmpty) {
      final outer = find.descendant(
        of: find.byKey(PocketSettings.screenKey),
        matching: find.byType(Scrollable),
      ).first;
      final position = tester.state<ScrollableState>(outer).position;
      position.jumpTo(position.minScrollExtent);
      await tester.pumpAndSettle();
      if (target.evaluate().isEmpty) {
        await tester.scrollUntilVisible(target, 160, scrollable: outer);
      }
    }
    await Scrollable.ensureVisible(tester.element(target), alignment: .35);
    await tester.pumpAndSettle();
  }

  Future<void> enter(WidgetTester tester, Key key, String value) async {
    await reveal(tester, key);
    await tester.enterText(find.byKey(key), value);
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Key key) async {
    await reveal(tester, key);
    await tester.tap(find.byKey(key));
    await tester.pumpAndSettle();
  }

  testWidgets('uses no preset endpoint or key and does not send on opening', (
    WidgetTester tester,
  ) async {
    final _FakePocketController controller = _FakePocketController();
    await pumpSettings(tester, controller);

    expect(find.byKey(PocketSettings.providerKey), findsOneWidget);
    expect(find.byKey(PocketSettings.endpointKey), findsOneWidget);
    expect(find.byKey(PocketSettings.modelKey), findsOneWidget);
    expect(find.byKey(PocketSettings.apiKey), findsOneWidget);
    await reveal(tester, const Key('perlica_pocket_archive_health'));
    expect(find.byKey(const Key('perlica_pocket_archive_health')), findsOneWidget);
    expect(find.textContaining('当前不可读取档案占用'), findsOneWidget);
    await reveal(tester, PocketSettings.endpointKey);
    final address = tester.widget<TextField>(find.byKey(PocketSettings.endpointKey));
    expect(address.decoration!.hintText, 'https://…/v1/chat/completions');
    expect(address.controller!.text, isEmpty);
    expect(tester.widget<TextField>(find.byKey(PocketSettings.apiKey)).controller!.text, isEmpty);
    expect(controller.configureCalls, 0);
    expect(controller.receivedKey, isNull);
    await reveal(tester, PocketSettings.localReminderStatusKey);
    expect(find.byKey(PocketSettings.localReminderStatusKey), findsOneWidget);
    expect(find.text('小佩前台建议'), findsOneWidget);
    expect(
      find.text('固定文字、独立于前台建议；不调用模型、不联网。每次一条，可单独取消。'),
      findsOneWidget,
    );
  });

  testWidgets('rejects HTTP even with explicit consent', (
    WidgetTester tester,
  ) async {
    final _FakePocketController controller = _FakePocketController();
    await pumpSettings(tester, controller);

    await enter(tester, PocketSettings.providerKey, '我的供应商');
    await enter(tester, PocketSettings.endpointKey,
      'http://api.example.test/v1/chat/completions',
    );
    await enter(tester, PocketSettings.modelKey, 'model-x');
    await enter(tester, PocketSettings.apiKey, 'test-secret');
    await tap(tester, PocketSettings.consentKey);
    await tap(tester, PocketSettings.saveKey);

    expect(controller.configureCalls, 0);
    expect(controller.receivedKey, isNull);
  });

  testWidgets('saves validated configuration without a network action', (
    WidgetTester tester,
  ) async {
    final _FakePocketController controller = _FakePocketController();
    await pumpSettings(tester, controller);

    await enter(tester, PocketSettings.providerKey, '我的供应商');
    await enter(tester, PocketSettings.endpointKey,
      'https://api.example.test/v1/chat/completions',
    );
    await enter(tester, PocketSettings.modelKey, 'model-x');
    await enter(tester, PocketSettings.apiKey, 'test-secret');
    await tap(tester, PocketSettings.consentKey);
    await tap(tester, PocketSettings.saveKey);

    expect(controller.configureCalls, 1);
    expect(controller.provider, '我的供应商');
    expect(controller.endpoint, 'https://api.example.test/v1/chat/completions');
    expect(controller.model, 'model-x');
    expect(controller.receivedKey, 'test-secret');
    expect(controller.receivedConsent, isTrue);
    expect(find.text('配置已保存；尚未发送任何对话'), findsOneWidget);
    expect(find.text('test-secret'), findsNothing);
  });

  testWidgets('editing provider details invalidates the prior consent', (
    WidgetTester tester,
  ) async {
    final _FakePocketController controller = _FakePocketController();
    await pumpSettings(tester, controller);

    await enter(tester, PocketSettings.providerKey, '供应商甲');
    await enter(tester, PocketSettings.endpointKey,
      'https://api.example.test/v1/chat/completions',
    );
    await enter(tester, PocketSettings.modelKey, 'model-x');
    await enter(tester, PocketSettings.apiKey, 'test-secret');
    await tap(tester, PocketSettings.consentKey);

    await enter(tester, PocketSettings.providerKey, '供应商乙');
    await tap(tester, PocketSettings.saveKey);

    expect(controller.configureCalls, 0);
    expect(controller.receivedKey, isNull);
  });

  testWidgets('shows record count without exposing history text', (
    WidgetTester tester,
  ) async {
    final _FakePocketController controller = _FakePocketController()
      ..turns = <PocketTurn>[
        PocketTurn(
          id: 'id-1',
          user: 'private user line',
          assistant: 'private assistant line',
          at: 1,
        ),
      ];
    tester.view.physicalSize = const Size(720, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await pumpSettings(tester, controller);

    await reveal(tester, const Key('perlica_pocket_record_count'));
    expect(find.byKey(const Key('perlica_pocket_record_count')), findsOneWidget);
    expect(find.text('本机已保存对话：1 条（此处不显示正文）'), findsOneWidget);
    expect(find.text('private user line'), findsNothing);
    expect(find.text('private assistant line'), findsNothing);
  });

  testWidgets('requires a second confirmation before clearing history', (
    WidgetTester tester,
  ) async {
    final _FakePocketController controller = _FakePocketController()
      ..historyEnabled = true
      ..turns = <PocketTurn>[
        PocketTurn(id: 'id-1', user: 'u', assistant: 'a', at: 1),
      ];
    tester.view.physicalSize = const Size(720, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await pumpSettings(tester, controller);

    await reveal(tester, PocketSettings.clearHistoryKey);
    expect(find.byKey(PocketSettings.clearHistoryKey), findsOneWidget);
    await tap(tester, PocketSettings.clearHistoryKey);
    expect(controller.clearCalls, 0);
    expect(find.text('永久清除小佩本机历史？'), findsOneWidget);

    await tester.tap(find.text('永久清除'));
    await tester.pumpAndSettle();
    expect(controller.clearCalls, 1);
  });
}
