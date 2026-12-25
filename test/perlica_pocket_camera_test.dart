import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_camera.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_photo.dart';
import 'package:luna/perlica/pocket_photo_preview.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/theme/luna_appearance.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';
import 'package:luna/widgets/luna_composer_drawer.dart';

const _cameraChannel = MethodChannel('com.luna.luna/perlica_pocket_camera');
const _pocketChannel = MethodChannel(PerlicaPocketBridge.channelName);
const _question = '请看看这张合成照片。';

// A tiny in-memory PNG; no camera, file, gallery, or device is involved.
final Uint8List _png = Uint8List.fromList(base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4lxLyHwAG0AK2KKWOEgAAAABJRU5ErkJggg==',
));

class _PocketFixture {
  final calls = <MethodCall>[];
  final photoRequests = <Map<Object?, Object?>>[];
  Object? captureResult;
  Object? captureError;

  Future<Object?> pocket(MethodCall call) async {
    calls.add(call);
    if (call.method == 'status') {
      expect(call.arguments, isNull);
      return <String, Object?>{
        'configured': true,
        'provider': 'camera-fixture',
        'endpoint': 'https://camera.fixture.invalid/v1/chat/completions',
        'model': 'fixture-vision',
        'revision': 'camera-r1',
        'history': true,
        'recall': true,
        'initiative': false,
      };
    }
    final args = call.arguments as Map<Object?, Object?>;
    expect(args['revision'], 'camera-r1');
    switch (call.method) {
      case 'load':
        return {'version': 0, 'data': ''};
      case 'chatPhoto':
        photoRequests.add(args);
        return {'id': args['id'], 'text': '照片回执'};
      default:
        fail('unexpected pocket method ${call.method}');
    }
  }
}

Finder _preview() => find.byType(PocketPhotoAttachmentPreview);
Finder _decoded(Finder owner) => find.descendant(
      of: owner,
      matching: find.byWidgetPredicate((w) => w is RawImage && w.image != null),
    );

Future<void> _mount(WidgetTester tester, PerlicaPocketController controller) async {
  await tester.pumpWidget(MaterialApp(
    theme: buildLunaTheme(),
    home: LunaThemeScope(
      resolved: LunaThemeResolver.resolve(
        LunaRustBridge.appearanceConfig.value,
        platformBrightness: Brightness.light,
      ),
      child: PocketChat(controller: controller),
    ),
  ));
  await tester.pumpAndSettle();
}

Future<PerlicaPocketController> _open() async {
  final controller = PerlicaPocketController();
  await controller.initialize();
  expect(controller.ready, isTrue, reason: controller.status);
  return controller;
}

Future<void> _tapCamera(WidgetTester tester) async {
  await tester.tap(find.byKey(LiquidGlassInputBar.plusButtonKey));
  await tester.pumpAndSettle();
  expect(find.text('拍照'), findsOneWidget);
  final shutter = find.byKey(LunaComposerPanel.cameraKey).hitTestable();
  expect(shutter, findsOneWidget);
  await tester.tap(shutter);
  await tester.pump();
}

Future<void> _waitDecoded(WidgetTester tester, Finder owner) async {
  for (var i = 0; i < 100 && _decoded(owner).evaluate().isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(_decoded(owner), findsOneWidget);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _PocketFixture fixture;
  late List<MethodCall> cameraCalls;

  setUp(() {
    fixture = _PocketFixture();
    cameraCalls = <MethodCall>[];
    messenger.setMockMethodCallHandler(_pocketChannel, fixture.pocket);
    messenger.setMockMethodCallHandler(_cameraChannel, (call) async {
      cameraCalls.add(call);
      if (call.method == 'capture' && fixture.captureError != null) throw fixture.captureError!;
      return fixture.captureResult;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(_pocketChannel, null);
    messenger.setMockMethodCallHandler(_cameraChannel, null);
  });

  testWidgets('拍照 opener captures synthetic bytes into preview, with no automatic chat', (tester) async {
    fixture.captureResult = Uint8List.fromList(_png);
    final controller = await _open();
    addTearDown(controller.dispose);
    await _mount(tester, controller);

    await _tapCamera(tester);
    await tester.pumpAndSettle();
    await _waitDecoded(tester, _preview());

    expect(cameraCalls.map((call) => call.method), ['capture']);
    expect(cameraCalls.single.arguments, isNull);
    expect(_preview(), findsOneWidget);
    expect(fixture.photoRequests, isEmpty);
    expect(fixture.calls.where((call) => call.method == 'chatPhoto'), isEmpty);
  });

  testWidgets('capture null leaves zero chat and permission denial gives fixed error without retry', (tester) async {
    final controller = await _open();
    addTearDown(controller.dispose);
    await _mount(tester, controller);
    await _tapCamera(tester);
    await tester.pumpAndSettle();
    expect(cameraCalls.map((call) => call.method), ['capture']);
    expect(_preview(), findsNothing);
    expect(fixture.photoRequests, isEmpty);

    fixture.captureError = PlatformException(code: 'POCKET_CAMERA_PERMISSION');
    await _tapCamera(tester);
    await tester.pumpAndSettle();
    expect(find.text('需要相机权限才能拍摄；请在系统提示中允许后重新点相机。'), findsOneWidget);
    expect(cameraCalls.map((call) => call.method), ['capture', 'capture']);
    expect(cameraCalls.every((call) => call.arguments == null), isTrue);
    expect(fixture.photoRequests, isEmpty);
  });

  testWidgets('later explicit send uses exact chatPhoto and does not archive', (tester) async {
    fixture.captureResult = Uint8List.fromList(_png);
    final controller = await _open();
    addTearDown(controller.dispose);
    await _mount(tester, controller);
    await _tapCamera(tester);
    await tester.pumpAndSettle();
    await _waitDecoded(tester, _preview());
    await tester.enterText(find.byType(TextField), _question);
    await tester.tap(find.byKey(LiquidGlassInputBar.sendButtonKey));
    await tester.pumpAndSettle();
    expect(find.text('发送这张图和文字？'), findsOneWidget);
    expect(fixture.photoRequests, isEmpty);
    await tester.tap(find.byKey(PocketChat.confirmExternalKey));
    await tester.pumpAndSettle();
    expect(fixture.photoRequests, hasLength(1));
    final request = fixture.photoRequests.single;
    expect(request.keys, unorderedEquals(['revision', 'id', 'system', 'text', 'mime', 'base64', 'consent']));
    expect(request['text'], _question);
    expect(request['mime'], anyOf('image/png', 'image/jpeg'));
    expect(request['consent'], isTrue);
    expect(fixture.calls.where((call) => call.method == 'commit'), isEmpty);
  });

  testWidgets('stale capture callback after pause and controller swap is ignored and cancelled', (tester) async {
    final pending = <Completer<Object?>>[Completer<Object?>(), Completer<Object?>()];
    var captureIndex = 0;
    messenger.setMockMethodCallHandler(_cameraChannel, (call) async {
      cameraCalls.add(call);
      if (call.method == 'capture') return pending[captureIndex++].future;
      return null;
    });
    final first = await _open();
    final second = await _open();
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    await _mount(tester, first);
    await _tapCamera(tester);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    pending[0].complete(Uint8List.fromList(_png));
    await tester.pumpAndSettle();
    expect(_preview(), findsNothing);
    expect(cameraCalls.map((call) => call.method), containsAllInOrder(['capture', 'cancel']));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _mount(tester, first);
    await _tapCamera(tester);
    await tester.pump();
    await _mount(tester, second);
    pending[1].complete(Uint8List.fromList(_png));
    await tester.pumpAndSettle();
    expect(_preview(), findsNothing);
    expect(cameraCalls.where((call) => call.method == 'cancel'), isNotEmpty);
  });

  testWidgets('late completion from an old shutter cannot cancel the next capture', (tester) async {
    final shots = List.generate(2, (_) => Completer<Object?>());
    var opened = 0;
    messenger.setMockMethodCallHandler(_cameraChannel, (call) async {
      cameraCalls.add(call);
      if (call.method == 'capture') return shots[opened++].future;
      return null;
    });
    final controller = await _open();
    addTearDown(controller.dispose);
    await _mount(tester, controller);
    await _tapCamera(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    await _tapCamera(tester);
    expect(opened, 2);
    shots[0].complete(Uint8List.fromList(_png));
    await tester.pumpAndSettle();
    expect(_preview(), findsNothing);
    expect(cameraCalls.map((call) => call.method), ['capture', 'cancel', 'capture']);
    shots[1].complete(Uint8List.fromList(_png));
    await _waitDecoded(tester, _preview());
    expect(fixture.photoRequests, isEmpty);
  });
}
