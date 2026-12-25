import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_sticker_dialog.dart';
import 'package:luna/perlica/pocket_stickers.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/theme/luna_appearance.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/luna_cute_controls.dart';
import 'package:luna/widgets/luna_glass_text_editor.dart';

const _pixel = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4lxLyHwAG0AK2KKWOEgAAAABJRU5ErkJggg==';
const _endpoint = 'https://pocket.fixture.invalid/custom/v1/chat/completions';
const _model = 'fixture-vision';
const _epoch = 'synthetic-approval-1';
const _stickerId = 'synthetic-private-name';

final _open = find.text('选择合成表情');
final _local = find.byKey(PocketStickerDialogKeys.local);
final _save = find.byKey(PocketStickerDialogKeys.save);
final _network = find.byKey(PocketStickerDialogKeys.network);
final _confirm = find.byKey(PocketStickerDialogKeys.confirm);
final _preview = find.byKey(PocketStickerDialogKeys.preview);

PocketStickerDestination? _destination({
  String endpoint = _endpoint,
  String model = _model,
  String? epoch = _epoch,
}) => PocketStickerDestination.tryCreate(
  endpoint: endpoint,
  model: model,
  epoch: epoch,
);

class _Scenario {
  _Scenario({required this.destination, this.canSave = false, this.pixels});

  PocketStickerDestination? destination;
  final bool canSave;
  final Uint8List? pixels;
  bool current = true;
  final decisions = <PocketStickerDecision?>[];
  final networkInvocations = <PocketStickerDecision>[];
  final navigator = GlobalKey<NavigatorState>();

  Future<void> mount(WidgetTester tester) async {
    final oldAppearance = LunaRustBridge.appearanceConfig.value;
    LunaRustBridge.appearanceConfig.value = lunaDefaultAppearance.copyWith(
      surfaceStyle: 'standard',
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(500, 800);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      LunaRustBridge.appearanceConfig.value = oldAppearance;
    });
    final sticker = PocketSticker.fromPng(
      id: _stickerId,
      png: pixels ?? base64Decode(_pixel),
    );
    await tester.pumpWidget(MaterialApp(
      theme: buildLunaTheme(),
      navigatorKey: navigator,
      home: Scaffold(
        body: Center(
          child: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                final decision = await showPocketStickerDialog(
                  context,
                  sticker: sticker,
                  canSaveLocally: canSave,
                  isCurrent: () => current,
                  currentDestination: () => destination,
                );
                decisions.add(decision);
                if (decision?.action == PocketStickerAction.showToPerlica) {
                  // Record a synthetic invocation; there is no native, disk
                  // or network service in this fixture.
                  networkInvocations.add(decision!);
                }
              },
              child: const Text('选择合成表情'),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tap(tester, _open);
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> chooseNetwork(WidgetTester tester) async {
    await tap(tester, _network);
    await _drainImageWork(tester, () => _preview.evaluate().isNotEmpty);
    expect(_preview.hitTestable(), findsOneWidget);
    expect(_confirm.hitTestable(), findsOneWidget);
  }
}

Future<void> _drainImageWork(WidgetTester tester, bool Function() ready) async {
  // Image decoding/re-encoding uses the Flutter engine's real async codec.
  for (var i = 0; i < 200 && !ready(); i++) {
    await tester.runAsync(() => Future<void>.delayed(
      const Duration(milliseconds: 10),
    ));
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(ready(), isTrue);
  await tester.pumpAndSettle();
}

Future<List<int>> _pixels(ui.Image image) async {
  final data = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes).toList();
}

Future<List<int>> _payloadPixels(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  try {
    final image = (await codec.getNextFrame()).image;
    try {
      return await _pixels(image);
    } finally {
      image.dispose();
    }
  } finally {
    codec.dispose();
  }
}

void main() {
  test('Network destination must be the exact safe configured endpoint', () {
    expect(_destination()!.endpoint, _endpoint);
    expect(_destination(epoch: null), isNull);
    expect(_destination(model: 'model\u202Espoof'), isNull);
    expect(_destination(endpoint: 'https://pocket.fixture.invalid'), isNull);
    expect(_destination(endpoint: '$_endpoint?abc=xyz'), isNull);
    expect(_destination(endpoint: 'http://pocket.fixture.invalid/chat/completions'), isNull);
  });

  testWidgets('Unconfigured route offers only local display, not save or network', (tester) async {
    final flow = _Scenario(destination: null);
    await flow.mount(tester);
    expect(find.byType(LunaGlassDialog), findsOneWidget);
    expect(_save, findsNothing);
    expect(tester.widget<OutlinedButton>(_network).onPressed, isNull);
    expect(flow.decisions, isEmpty);
    await flow.tap(tester, _local);
    final decision = flow.decisions.single!;
    expect(decision.action, PocketStickerAction.localOnce);
    expect(decision.photo, isNull);
    expect(decision.destination, isNull);
    expect(flow.networkInvocations, isEmpty);
  });

  testWidgets('Granted save is separate from local display and model consent', (tester) async {
    final flow = _Scenario(destination: _destination(), canSave: true);
    await flow.mount(tester);
    await flow.tap(tester, _save);
    final decision = flow.decisions.single!;
    expect(decision.action, PocketStickerAction.saveLocally);
    expect(decision.photo, isNull);
    expect(decision.destination, isNull);
    expect(flow.networkInvocations, isEmpty);
  });

  testWidgets('Cancellation at either step never authorizes a model', (tester) async {
    final flow = _Scenario(destination: _destination());
    await flow.mount(tester);
    await flow.tap(tester, find.text('取消'));
    expect(flow.decisions, [null]);
    await flow.tap(tester, _open);
    await flow.chooseNetwork(tester);
    expect(flow.networkInvocations, isEmpty);
    await flow.tap(tester, find.text('取消'));
    expect(flow.decisions, [null, null]);
    expect(flow.networkInvocations, isEmpty);
  });

  testWidgets('Visible fixed prompt and exact final pixels are approved once', (tester) async {
    final destination = _destination();
    final flow = _Scenario(destination: destination);
    await flow.mount(tester);
    await flow.chooseNetwork(tester);
    expect(find.text('地址：$_endpoint'), findsOneWidget);
    expect(find.text('模型：$_model'), findsOneWidget);
    expect(find.text('本次消息：$pocketStickerReplyText'), findsOneWidget);
    expect(find.textContaining('不带聊天历史，不写入本机档案'), findsOneWidget);
    expect(find.textContaining('只接收文字回复'), findsOneWidget);
    expect(find.textContaining(_stickerId), findsNothing);
    expect(find.byType(TextField), findsNothing);
    expect(flow.decisions, isEmpty);
    expect(flow.networkInvocations, isEmpty);
    final image = tester.widget<RawImage>(_preview).image!;
    final previewPixels = await tester.runAsync(() => _pixels(image));
    expect(previewPixels, hasLength(4));

    await flow.tap(tester, _confirm);
    final decision = flow.networkInvocations.single;
    expect(flow.decisions.single, same(decision));
    expect(decision.destination, same(destination));
    expect(decision.destination!.epoch, _epoch);
    final photo = decision.photo!;
    expect(photo.mime, 'image/png');
    expect((photo.width, photo.height), (1, 1));
    expect(photo.toJson().keys, unorderedEquals(['mime', 'base64', 'width', 'height']));
    expect(await tester.runAsync(() => _payloadPixels(photo.bytes)), previewPixels);
    expect(_preview, findsNothing);
  });

  testWidgets('Configuration changed before choosing or authorizing is rejected', (tester) async {
    final flow = _Scenario(destination: _destination());
    await flow.mount(tester);
    flow.destination = _destination(model: 'changed-model');
    await flow.tap(tester, _network);
    expect(_confirm, findsNothing);
    expect(flow.decisions, [null]);

    await flow.tap(tester, _open);
    await flow.chooseNetwork(tester);
    flow.destination = _destination(model: 'changed-model', epoch: 'new-epoch');
    await flow.tap(tester, _confirm);
    expect(flow.decisions, [null, null]);
    expect(flow.networkInvocations, isEmpty);
  });

  testWidgets('Undecodable sticker pixels do not lead to approval', (tester) async {
    final bytes = base64Decode(_pixel);
    // Leave framing and dimensions intact for PocketSticker, but give the
    // native decoder an invalid IHDR color type.
    bytes[25] = 0xff;
    final flow = _Scenario(destination: _destination(), pixels: bytes);
    await flow.mount(tester);
    await flow.tap(tester, _network);
    await _drainImageWork(tester, () => flow.decisions.isNotEmpty);
    expect(_preview, findsNothing);
    expect(_confirm, findsNothing);
    expect(flow.decisions, [null]);
    expect(flow.networkInvocations, isEmpty);
    dismissLunaToast();
    await tester.pumpAndSettle();
  });

  testWidgets('Owner invalidation while approval is visible prevents a decision', (tester) async {
    final flow = _Scenario(destination: _destination());
    await flow.mount(tester);
    await flow.chooseNetwork(tester);
    flow.current = false;
    await flow.tap(tester, _confirm);
    expect(flow.decisions, [null]);
    expect(flow.networkInvocations, isEmpty);
  });

  testWidgets('Navigation away before the approval route fully exits prevents a decision', (tester) async {
    final flow = _Scenario(destination: _destination());
    await flow.mount(tester);
    await flow.chooseNetwork(tester);
    await tester.tap(_confirm);
    final navigator = flow.navigator.currentState!;
    // Only the outgoing confirmation has been popped. The new route becomes
    // current before the helper can return a network decision to the caller.
    final nextRoute = navigator.push<void>(MaterialPageRoute<void>(
      builder: (context) => const Scaffold(body: Text('另一个页面')),
    ));
    await tester.pumpAndSettle();
    expect(find.text('另一个页面'), findsOneWidget);
    expect(flow.decisions, [null]);
    expect(flow.networkInvocations, isEmpty);
    navigator.pop();
    await tester.pumpAndSettle();
    await nextRoute;
  });
}
