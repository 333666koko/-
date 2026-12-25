import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_endpoint.dart';
import 'package:luna/perlica/pocket_settings.dart';
import 'package:luna/screens/model_config_controls.dart';
import 'package:luna/widgets/luna_cute_controls.dart';

class _ProbeController extends PerlicaPocketController {
  final discoveries = <(String endpoint, String key)>[];
  final tests = <(String endpoint, String key, String model)>[];
  final saves = <(String provider, String endpoint, String model, String key)>[];

  Completer<List<String>>? pendingModels;
  Completer<bool>? pendingTest;
  int cancellations = 0;

  @override
  bool configured = false;
  @override
  String provider = '';
  @override
  String endpoint = '';
  @override
  String model = '';
  @override
  String get confirmationEpoch => 'test-epoch';

  @override
  Future<List<String>> discoverModels({
    required String endpoint,
    required String apiKey,
  }) {
    discoveries.add((endpoint, apiKey));
    return pendingModels?.future ?? Future.value(const <String>[]);
  }

  @override
  Future<bool> testModel({
    required String endpoint,
    required String apiKey,
    required String model,
  }) {
    tests.add((endpoint, apiKey, model));
    return pendingTest?.future ?? Future.value(false);
  }

  @override
  void cancelModelProbe() => cancellations++;

  @override
  Future<void> configure({
    required String provider,
    required String endpoint,
    required String model,
    required String apiKey,
    required bool consent,
  }) async {
    if (!consent) throw StateError('explicit consent is required');
    saves.add((provider, endpoint, model, apiKey));
    configured = true;
    this.provider = provider;
    this.endpoint = endpoint;
    this.model = model;
    notifyListeners();
  }
}

const _baseUrl = 'https://gateway.example.test/teams/private/v1';
const _chatUrl = '$_baseUrl/chat/completions';
const _modelsUrl = '$_baseUrl/models';
const _syntheticKey = 'mock-only-key';

Future<void> _open(WidgetTester tester, _ProbeController controller) async {
  await tester.pumpWidget(
    MaterialApp(home: PocketSettings(controller: controller)),
  );
  await tester.pumpAndSettle();
}

Future<void> _enter(WidgetTester tester, Key key, String text) async {
  final field = find.byKey(key);
  await _reveal(tester, field);
  await tester.enterText(field, text);
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Key key) async {
  final target = find.byKey(key);
  await _reveal(tester, target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _reveal(WidgetTester tester, Finder target) async {
  if (target.evaluate().isEmpty) {
    final page = find.byKey(PocketSettings.screenKey);
    final outer = find.descendant(of: page, matching: find.byType(Scrollable)).first;
    final scroll = tester.state<ScrollableState>(outer);
    scroll.position.jumpTo(scroll.position.minScrollExtent);
    await tester.pumpAndSettle();
    if (target.evaluate().isEmpty) {
      await tester.scrollUntilVisible(target, 160, scrollable: outer);
    }
  }
  await Scrollable.ensureVisible(tester.element(target), alignment: .35);
  await tester.pumpAndSettle();
}

TextEditingController _input(WidgetTester tester, Key key) =>
    tester.widget<TextField>(find.byKey(key)).controller!;

void main() {
  test('normalizes explicit HTTPS origins, base paths and complete paths', () {
    final bare = normalizePocketEndpoint(' HTTPS://Gateway.Example.Test/ ');
    expect(
      bare?.chat.toString(),
      'https://gateway.example.test/v1/chat/completions',
    );
    expect(bare?.models.toString(), 'https://gateway.example.test/v1/models');
    expect(bare?.providerFallback, 'gateway.example.test');

    for (final raw in [
      _baseUrl,
      '$_baseUrl///',
      _chatUrl,
      '$_chatUrl/',
    ]) {
      final endpoint = normalizePocketEndpoint(raw);
      expect(endpoint?.chat.toString(), _chatUrl, reason: raw);
      expect(endpoint?.models.toString(), _modelsUrl, reason: raw);
    }

    final port = normalizePocketEndpoint('https://gateway.example.test:8443/api');
    expect(
      port?.models.toString(),
      'https://gateway.example.test:8443/api/models',
    );
  });

  test('rejects malformed addresses and even empty forbidden URL components', () {
    final invalid = [
      '',
      'gateway.example.test/v1',
      'http://gateway.example.test/v1',
      'https:///v1',
      'https://@gateway.example.test/v1',
      'https://name:pass@gateway.example.test/v1',
      '$_baseUrl?',
      '$_baseUrl#',
      '$_baseUrl?x=y',
      '$_baseUrl#fragment',
      '$_baseUrl\t',
      '\n$_baseUrl',
      '$_baseUrl/\u009f',
      '$_baseUrl/\u202e',
      '$_baseUrl/%00/../v1',
      '$_baseUrl/../other',
      '$_baseUrl/%2e/other',
      '$_baseUrl//other',
      '$_baseUrl/%0D',
      '$_baseUrl/%5cusers',
      '$_baseUrl/%no',
      '$_baseUrl/with space',
      'https://gateway.example.test:0/v1',
      'https://gateway.example.test:65536/v1',
    ];
    for (final raw in invalid) {
      expect(normalizePocketEndpoint(raw), isNull, reason: raw);
    }
  });

  testWidgets('native settings preview the final URL and save locally', (
    tester,
  ) async {
    final controller = _ProbeController();
    await _open(tester, controller);
    expect(find.byType(LunaSettingsPage), findsOneWidget);
    expect(find.byType(LunaGlassPageHeader), findsOneWidget);
    expect(find.byType(LunaModelNetworkActions), findsOneWidget);
    expect(_input(tester, PocketSettings.endpointKey).text, isEmpty);
    expect(_input(tester, PocketSettings.apiKey).text, isEmpty);
    expect(controller.discoveries, isEmpty);
    expect(controller.tests, isEmpty);

    await _enter(tester, PocketSettings.endpointKey, ' $_baseUrl/ ');
    final preview = tester.widget<SelectableText>(
      find.byKey(PocketSettings.finalEndpointKey),
    );
    expect(preview.data, _chatUrl);
    expect(
      tester
          .widget<TextField>(find.byKey(PocketSettings.endpointKey))
          .textInputAction,
      TextInputAction.next,
    );
    await _enter(tester, PocketSettings.apiKey, _syntheticKey);
    expect(
      tester.widget<TextField>(find.byKey(PocketSettings.apiKey)).obscureText,
      isTrue,
    );
    await _enter(tester, PocketSettings.modelKey, 'direct-model');
    await _tap(tester, PocketSettings.consentKey);
    await _tap(tester, PocketSettings.saveKey);

    expect(controller.saves, [
      ('gateway.example.test', _chatUrl, 'direct-model', _syntheticKey),
    ]);
    expect(controller.discoveries, isEmpty);
    expect(controller.tests, isEmpty);
    await _reveal(tester, find.byKey(PocketSettings.apiKey));
    expect(_input(tester, PocketSettings.apiKey).text, isEmpty);
  });

  testWidgets('small phone can scroll to authorization and back to API fields', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = _ProbeController();
    await _open(tester, controller);
    await _enter(tester, PocketSettings.endpointKey, _baseUrl);
    await _enter(tester, PocketSettings.apiKey, _syntheticKey);
    await _enter(tester, PocketSettings.modelKey, 'narrow-model');
    await _tap(tester, PocketSettings.consentKey);
    await _tap(tester, PocketSettings.saveKey);
    expect(controller.saves, [
      ('gateway.example.test', _chatUrl, 'narrow-model', _syntheticKey),
    ]);
    await _reveal(tester, find.byKey(PocketSettings.apiKey));
    expect(_input(tester, PocketSettings.apiKey).text, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('long pasted addresses stay intact and Next moves through fields', (
    tester,
  ) async {
    final controller = _ProbeController();
    await _open(tester, controller);
    final prefix = List.filled(18, 'project-id-segment').join('/');
    final pasted = 'https://gateway.example.test/$prefix/v1/';
    await _enter(tester, PocketSettings.endpointKey, pasted);
    expect(_input(tester, PocketSettings.endpointKey).text, pasted);
    expect(
      tester
          .widget<SelectableText>(find.byKey(PocketSettings.finalEndpointKey))
          .data,
      'https://gateway.example.test/$prefix/v1/chat/completions',
    );

    bool focused(Key field) => tester
        .widget<EditableText>(
          find.descendant(
            of: find.byKey(field),
            matching: find.byType(EditableText),
          ),
        )
        .focusNode
        .hasFocus;

    for (final key in [
      PocketSettings.providerKey,
      PocketSettings.apiKey,
      PocketSettings.modelKey,
    ]) {
      await tester.testTextInput.receiveAction(TextInputAction.next);
      await tester.pumpAndSettle();
      expect(focused(key), isTrue);
    }
    expect(controller.discoveries, isEmpty);
    expect(controller.tests, isEmpty);
  });

  testWidgets('list and test confirmations are one-shot and do not save', (
    tester,
  ) async {
    final controller = _ProbeController()..pendingModels = Completer();
    await _open(tester, controller);
    await _enter(tester, PocketSettings.endpointKey, _baseUrl);
    await _enter(tester, PocketSettings.apiKey, _syntheticKey);
    await _tap(tester, PocketSettings.fetchModelsKey);
    expect(find.text('GET $_modelsUrl'), findsOneWidget);
    expect(find.textContaining('可能记录或收费'), findsOneWidget);
    expect(find.textContaining('不发送聊天、人设或历史'), findsOneWidget);
    expect(controller.discoveries, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(controller.discoveries, isEmpty);

    await _tap(tester, PocketSettings.fetchModelsKey);
    await _tap(tester, PocketSettings.confirmProbeKey);
    expect(controller.discoveries, [(_chatUrl, _syntheticKey)]);
    controller.pendingModels!.complete([
      'one-model',
      'one-model',
      'bad\nmodel',
      'reflected-$_syntheticKey',
    ]);
    await tester.pumpAndSettle();
    expect(find.text('one-model'), findsOneWidget);
    expect(find.text('bad\nmodel'), findsNothing);
    expect(find.text('reflected-$_syntheticKey'), findsNothing);
    await tester.tap(find.text('one-model'));
    await tester.pumpAndSettle();
    expect(_input(tester, PocketSettings.modelKey).text, 'one-model');
    expect(controller.saves, isEmpty);

    await _tap(tester, PocketSettings.testConnectionKey);
    expect(find.text('POST $_chatUrl'), findsOneWidget);
    expect(find.text('模型：one-model'), findsOneWidget);
    expect(find.textContaining('固定的合成问候'), findsOneWidget);
    expect(controller.tests, isEmpty);
    await _tap(tester, PocketSettings.confirmProbeKey);
    expect(controller.tests, [(_chatUrl, _syntheticKey, 'one-model')]);
    expect(find.textContaining('配置未改动'), findsOneWidget);
    expect(controller.saves, isEmpty);
  });

  testWidgets('a pending model list is invalidated by draft edits', (
    tester,
  ) async {
    final controller = _ProbeController()..pendingModels = Completer();
    await _open(tester, controller);
    await _enter(tester, PocketSettings.endpointKey, _baseUrl);
    await _enter(tester, PocketSettings.apiKey, _syntheticKey);
    await _tap(tester, PocketSettings.fetchModelsKey);
    await _tap(tester, PocketSettings.confirmProbeKey);
    expect(controller.discoveries, hasLength(1));

    await _enter(
      tester,
      PocketSettings.endpointKey,
      'https://other.example.test',
    );
    expect(controller.cancellations, 1);
    controller.pendingModels!.complete(['stale-model']);
    await tester.pumpAndSettle();
    expect(find.text('stale-model'), findsNothing);
    expect(find.byKey(PocketSettings.probeStatusKey), findsNothing);
    expect(controller.saves, isEmpty);
  });

  testWidgets('background clears draft key and invalidates open consent', (
    tester,
  ) async {
    final controller = _ProbeController();
    await _open(tester, controller);
    await _enter(tester, PocketSettings.endpointKey, _baseUrl);
    await _enter(tester, PocketSettings.apiKey, _syntheticKey);
    await _tap(tester, PocketSettings.fetchModelsKey);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    await _tap(tester, PocketSettings.confirmProbeKey);
    await _reveal(tester, find.byKey(PocketSettings.apiKey));
    expect(_input(tester, PocketSettings.apiKey).text, isEmpty);
    expect(controller.discoveries, isEmpty);
    expect(controller.saves, isEmpty);
  });

  for (final openConfirmation in [false, true]) {
    testWidgets(
      'delayed key paste is discarded after ${openConfirmation ? 'confirmation opens' : 'backgrounding'}',
      (tester) async {
        final reply = Completer<Map<String, String>>();
        int reads = 0;
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method != 'Clipboard.getData') return null;
          reads++;
          return reply.future;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));

        final controller = _ProbeController();
        await _open(tester, controller);
        await _enter(tester, PocketSettings.endpointKey, _baseUrl);
        await _enter(tester, PocketSettings.apiKey, _syntheticKey);
        final editable = find.descendant(
          of: find.byKey(PocketSettings.apiKey),
          matching: find.byType(EditableText),
        );
        Actions.invoke(
          tester.element(editable),
          const PasteTextIntent(SelectionChangedCause.keyboard),
        );
        await tester.pump();
        expect(reads, 1);

        if (openConfirmation) {
          await _tap(tester, PocketSettings.fetchModelsKey);
          expect(find.byKey(PocketSettings.confirmProbeKey), findsOneWidget);
        } else {
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          await tester.pump();
        }
        reply.complete({'text': 'late-clipboard-key'});
        await tester.pumpAndSettle();
        if (openConfirmation) {
          await _tap(tester, PocketSettings.confirmProbeKey);
          expect(controller.discoveries, [(_chatUrl, _syntheticKey)]);
        } else {
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          await tester.pumpAndSettle();
          expect(controller.discoveries, isEmpty);
        }
        await _reveal(tester, find.byKey(PocketSettings.apiKey));
        expect(
          _input(tester, PocketSettings.apiKey).text,
          openConfirmation ? _syntheticKey : isEmpty,
        );
        expect(controller.saves, isEmpty);
      },
    );
  }

  testWidgets('leaving settings cancels an in-flight test safely', (tester) async {
    final controller = _ProbeController()..pendingTest = Completer();
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute<void>(
                  builder: (_) => PocketSettings(controller: controller),
                ),
              ),
              child: const Text('open settings'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open settings'));
    await tester.pumpAndSettle();
    await _enter(tester, PocketSettings.endpointKey, _baseUrl);
    await _enter(tester, PocketSettings.apiKey, _syntheticKey);
    await _enter(tester, PocketSettings.modelKey, 'pending-model');
    await _tap(tester, PocketSettings.testConnectionKey);
    await _tap(tester, PocketSettings.confirmProbeKey);
    expect(controller.tests, hasLength(1));

    await _tap(tester, PocketSettings.backKey);
    expect(controller.cancellations, 1);
    controller.pendingTest!.complete(true);
    await tester.pumpAndSettle();
    expect(find.byKey(PocketSettings.screenKey), findsNothing);
    expect(find.textContaining('连接测试通过'), findsNothing);
    expect(controller.saves, isEmpty);
  });

  testWidgets('reuses the dedicated saved key only for the same target', (
    tester,
  ) async {
    final controller = _ProbeController()
      ..configured = true
      ..endpoint = _chatUrl
      ..model = 'saved-model';
    await _open(tester, controller);
    await _tap(tester, PocketSettings.testConnectionKey);
    expect(find.text('使用此前保存的小佩专用密钥。'), findsOneWidget);
    await _tap(tester, PocketSettings.confirmProbeKey);
    expect(controller.tests, [(_chatUrl, '', 'saved-model')]);

    await _enter(
      tester,
      PocketSettings.endpointKey,
      'https://different.example.test/v1',
    );
    await _tap(tester, PocketSettings.testConnectionKey);
    expect(find.byKey(PocketSettings.confirmProbeKey), findsNothing);
    expect(controller.tests, hasLength(1));
    expect(controller.saves, isEmpty);
  });
}
