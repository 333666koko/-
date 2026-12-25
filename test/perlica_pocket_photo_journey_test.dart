import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_photo.dart';
import 'package:luna/perlica/pocket_photo_preview.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/theme/luna_appearance.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';
import 'package:luna/widgets/luna_chat_feed.dart';
import 'package:luna/widgets/luna_cute_controls.dart';

// Real PocketChat, media Dart picker, safe encoder, controller and Dart bridge.
// Native channels are synthetic only; the picked PNG exists only in memory.
const _pocketChannel = MethodChannel(PerlicaPocketBridge.channelName);
const _mediaChannel = MethodChannel('com.luna.luna/media');
const _oldQuestion = '今天画了一座青色灯塔。';
const _oldReply = '灯塔可以再添一盏小灯。';
const _question = '请看这张蓝色图案。';
const _photoReply = '合成图文模型回执。';
const _textQuestion = '今天要画纸船。';
const _textReply = '合成文字模型回执。';
const _metadata = 'SYNTHETIC_PICKED_PHOTO_METADATA';
const _fileName = 'synthetic-private-source.png';

List<int> _u32(int value) => [
  (value >>> 24) & 255, (value >>> 16) & 255,
  (value >>> 8) & 255, value & 255,
];

int _crc32(List<int> bytes) {
  var crc = 0xffffffff;
  for (final byte in bytes) {
    crc ^= byte;
    for (var bit = 0; bit < 8; bit++) {
      crc = (crc >>> 1) ^ ((crc & 1) == 1 ? 0xedb88320 : 0);
    }
  }
  return crc ^ 0xffffffff;
}

List<int> _chunk(String name, List<int> data) {
  final payload = [...ascii.encode(name), ...data];
  return [..._u32(data.length), ...payload, ..._u32(_crc32(payload))];
}

// The source has a forbidden text chunk and is wider than the preview encoder
// limit. A raw/pass-through attachment cannot satisfy the journey assertions.
Uint8List _png({int width = 3072, int height = 2, int red = 64}) {
  final pixels = <int>[
    for (var y = 0; y < height; y++) ...[
      0,
      for (var x = 0; x < width; x++) ...[red, 128, 192],
    ],
  ];
  return Uint8List.fromList([
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
    ..._chunk('IHDR', [..._u32(width), ..._u32(height), 8, 2, 0, 0, 0]),
    ..._chunk('tEXt', ascii.encode('Comment\u0000$_metadata/$_fileName')),
    ..._chunk('IDAT', zlib.encode(pixels)),
    ..._chunk('IEND', []),
  ]);
}

class _OfflineBridge {
  static const revision = 'photo-journey-r1';
  final calls = <String>[];
  final textRequests = <Map<Object?, Object?>>[];
  final photoRequests = <Map<Object?, Object?>>[];
  final loads = <(int, String)>[];
  String nextTextReply = _oldReply;
  String archive = '';
  int version = 0;

  Future<Object?> handle(MethodCall call) async {
    calls.add(call.method);
    if (call.method == 'status') {
      expect(call.arguments, isNull);
      return <String, Object?>{
        'configured': true,
        'provider': 'photo-journey-fixture',
        'endpoint': 'https://photo-pocket.fixture.invalid/v1/chat/completions',
        'model': 'fixture-vision',
        'revision': revision,
        'history': true,
        'recall': true,
        'initiative': false,
      };
    }
    final args = call.arguments as Map<Object?, Object?>;
    expect(args['revision'], revision);
    switch (call.method) {
      case 'load':
        expect(args.keys, unorderedEquals(['revision']));
        loads.add((version, archive));
        return {'version': version, 'data': archive};
      case 'commit':
        expect(args.keys, unorderedEquals(['revision', 'version', 'data']));
        expect(args['version'], version);
        archive = args['data']! as String;
        return {'version': ++version};
      case 'chat':
        textRequests.add(args);
        expect(args.keys, unorderedEquals([
          'revision', 'id', 'messages', 'includeContext', 'consent',
        ]));
        expect(args['consent'], isTrue);
        final messages = (args['messages'] as List).cast<Map>();
        expect(messages.first['role'], 'system');
        expect(messages.last['role'], 'user');
        for (final row in messages) {
          expect(row.keys, unorderedEquals(['role', 'content']));
          expect(row['content'], isA<String>());
        }
        if (args['includeContext'] == false) expect(messages, hasLength(2));
        return {'id': args['id'], 'text': nextTextReply};
      case 'chatPhoto':
        photoRequests.add(args);
        expect(args.keys, unorderedEquals([
          'revision', 'id', 'system', 'text', 'mime', 'base64', 'consent',
        ]));
        expect(args['id'], isA<String>());
        expect(args['id'], isNotEmpty);
        expect(args['consent'], isTrue);
        return {'id': args['id'], 'text': _photoReply};
      default:
        fail('Unexpected Pocket native method: ${call.method}');
    }
  }
}

Future<void> _sendText(PerlicaPocketController pocket, String text) async {
  expect(await pocket.send(text,
    confirmExternal: true,
    externalEpoch: pocket.confirmationEpoch,
    confirmedText: text,
  ), isTrue, reason: pocket.status);
}

Future<void> _mount(WidgetTester tester, PerlicaPocketController pocket) async {
  await tester.pumpWidget(MaterialApp(
    theme: buildLunaTheme(),
    home: LunaThemeScope(
      resolved: LunaThemeResolver.resolve(
        LunaRustBridge.appearanceConfig.value,
        platformBrightness: Brightness.light,
      ),
      child: PocketChat(controller: pocket),
    ),
  ));
  await tester.pumpAndSettle();
}

Future<void> _waitForIo(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 200 && !ready(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(ready(), isTrue, reason: 'Timed out waiting for local image I/O or decoding');
  await tester.pumpAndSettle();
}

Finder _decodedImageUnder(Finder owner) => find.descendant(
  of: owner,
  matching: find.byWidgetPredicate((widget) => widget is RawImage && widget.image != null),
);

Future<void> _unmount(WidgetTester tester) async {
  dismissLunaToast();
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _OfflineBridge native;
  late DateTime now;

  setUp(() {
    native = _OfflineBridge();
    now = DateTime.now().subtract(const Duration(minutes: 4));
    messenger.setMockMethodCallHandler(_pocketChannel, native.handle);
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(_pocketChannel, null);
    messenger.setMockMethodCallHandler(_mediaChannel, null);
  });

  Future<PerlicaPocketController> open() async {
    final pocket = PerlicaPocketController(now: () => now);
    await pocket.initialize();
    expect(pocket.ready, isTrue, reason: pocket.status);
    expect(pocket.historyEnabled, isTrue);
    expect(pocket.recallEnabled, isTrue);
    return pocket;
  }

  testWidgets('Picked source is locally re-encoded, previewed, and only confirmed photo goes once; cold reopen restores only text', (tester) async {
    final source = _png();
    final mediaCalls = <String>[];
    messenger.setMockMethodCallHandler(_mediaChannel, (call) async {
      mediaCalls.add(call.method);
      expect(call.method, 'pickPocketPhoto');
      expect(call.arguments, <String, Object?>{});
      return source;
    });
    final oldAppearance = LunaRustBridge.appearanceConfig.value;
    LunaRustBridge.appearanceConfig.value = lunaDefaultAppearance.copyWith(surfaceStyle: 'standard');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(500, 1080);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      LunaRustBridge.appearanceConfig.value = oldAppearance;
    });

    final pocket = await open();
    await _sendText(pocket, _oldQuestion);
    now = now.add(const Duration(seconds: 1));
    expect(pocket.needsConfirmation, isFalse);
    expect(pocket.canIncludeRecentContext, isTrue);
    expect(pocket.canIncludeSavedContext, isTrue);
    expect(pocket.savedTurnCount, 1);
    final archive = native.archive;
    final version = native.version;
    final before = native.calls.length;
    final textCount = native.textRequests.length;
    expect(textCount, 1);
    await _mount(tester, pocket);

    // Go through the same drawer and private picker route as a real user. No direct
    // injection of a prepared photo into controller or widget state.
    await tester.tap(find.byKey(LiquidGlassInputBar.plusButtonKey));
    await tester.pumpAndSettle();
    expect(find.text('相册'), findsOneWidget);
    await tester.tap(find.byKey(LiquidGlassInputBar.photoActionKey));
    final draft = find.byType(PocketPhotoAttachmentPreview);
    await _waitForIo(tester, () => _decodedImageUnder(draft).evaluate().isNotEmpty);
    expect(draft, findsOneWidget);
    final prepared = tester.widget<PocketPhotoAttachmentPreview>(draft).photo;
    expect(prepared.mime, 'image/png');
    expect((prepared.width, prepared.height), (1536, 1));
    expect(prepared.base64, isNot(base64Encode(source)));
    expect(latin1.decode(prepared.bytes), isNot(contains(_metadata)));
    expect(prepared.byteLength, lessThanOrEqualTo(PocketPhoto.maxBytes));
    expect(mediaCalls, ['pickPocketPhoto']);
    expect(native.calls.skip(before), isEmpty);
    expect(native.textRequests, hasLength(textCount));
    expect(native.photoRequests, isEmpty);

    await tester.enterText(find.byType(TextField), _question);
    await tester.pumpAndSettle();
    final title = find.text('发送这张图和文字？');
    final dialog = find.byType(Dialog);
    final preview = find.descendant(of: dialog, matching: find.byType(PocketPhotoAttachmentPreview));
    final send = find.byKey(LiquidGlassInputBar.sendButtonKey);
    Future<void> verifyConfirmation() async {
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(title.hitTestable(), findsOneWidget);
      await _waitForIo(tester, () => _decodedImageUnder(preview).evaluate().isNotEmpty);
      expect(preview.hitTestable(), findsOneWidget);
      final widget = tester.widget<PocketPhotoAttachmentPreview>(preview);
      expect(widget.photo, same(prepared));
      expect(widget.onCancel, isNull);
      expect(find.descendant(of: dialog, matching: find.text(_question)), findsOneWidget);
      expect(find.textContaining('fixture-vision'), findsOneWidget);
      expect(find.textContaining('不会发送文件名、原图元数据或旧记录'), findsOneWidget);
      expect(find.textContaining('本轮不保存，不带入记录'), findsOneWidget);
      expect(find.descendant(of: dialog, matching: find.text(_oldQuestion)), findsNothing);
      expect(native.calls.skip(before), isEmpty);
      expect(native.textRequests, hasLength(textCount));
      expect(native.photoRequests, isEmpty);
    }

    await verifyConfirmation();
    await tester.tap(find.byKey(PocketChat.cancelExternalKey));
    await tester.pumpAndSettle();
    expect(title, findsNothing);
    expect(tester.widget<PocketPhotoAttachmentPreview>(draft).photo, same(prepared));
    expect(native.calls.skip(before), isEmpty);
    expect(native.textRequests, hasLength(textCount));
    expect(native.photoRequests, isEmpty);
    expect(native.archive, archive);
    expect(native.version, version);
    expect(pocket.turns, hasLength(1));

    // The prior text grant is already active, yet the photo still needs this
    // separate per-attempt confirmation; cancellation never downgrades to chat.
    await verifyConfirmation();
    await tester.tap(find.byKey(PocketChat.confirmExternalKey));
    await tester.pumpAndSettle();
    expect(native.calls.skip(before), ['chatPhoto']);
    expect(native.textRequests, hasLength(textCount));
    expect(native.photoRequests, hasLength(1));
    final request = native.photoRequests.single;
    final turn = pocket.turns.singleWhere((row) => row.user == _question);
    expect(request, {
      'revision': _OfflineBridge.revision,
      'id': turn.id,
      'system': allOf(contains('你是佩丽卡（小佩）'), contains('不要使用或暗示任何旧上下文')),
      'text': _question,
      'mime': 'image/png',
      'base64': prepared.base64,
      'consent': true,
    });
    final envelope = jsonEncode(request);
    for (final marker in [_oldQuestion, _oldReply, _fileName, _metadata, base64Encode(source)]) {
      expect(envelope, isNot(contains(marker)));
    }
    expect(turn.userPhoto, same(prepared));
    expect(turn.assistant, _photoReply);
    expect(pocket.savedTurnCount, 1);
    expect(native.version, version);
    expect(native.archive, archive);
    for (final marker in [_question, _photoReply, prepared.base64, _fileName, _metadata]) {
      expect(native.archive, isNot(contains(marker)));
    }
    expect(draft, findsNothing);
    final bubble = find.byKey(ValueKey('pocket-photo-${turn.id}:user'));
    final feed = find.byType(LunaChatFeed);
    expect(find.descendant(of: feed, matching: bubble), findsOneWidget);
    await _waitForIo(tester, () => _decodedImageUnder(bubble).evaluate().isNotEmpty);
    expect(_decodedImageUnder(bubble).hitTestable(), findsOneWidget);
    expect(tester.widget<RawImage>(_decodedImageUnder(bubble)).image!.width, 640);
    expect(find.text(_question), findsOneWidget);
    expect(find.text(_photoReply), findsOneWidget);
    expect(pocket.canIncludeRecentContext, isFalse);
    expect(pocket.canIncludeSavedContext, isFalse);

    await _unmount(tester);
    await pocket.pendingWrites;
    pocket.dispose();
    final beforeReopen = native.calls.length;
    final reopened = await open();
    expect(native.calls.skip(beforeReopen), ['status', 'load']);
    expect(native.loads.last, (version, archive));
    expect(reopened.needsConfirmation, isTrue);
    expect(reopened.savedTurnCount, 1);
    expect(reopened.turns.single.user, _oldQuestion);
    expect(reopened.turns.single.assistant, _oldReply);
    expect(reopened.turns.single.userPhoto, isNull);
    await _mount(tester, reopened);
    expect(find.text(_oldQuestion), findsOneWidget);
    expect(find.text(_question), findsNothing);
    expect(find.text(_photoReply), findsNothing);
    expect(bubble, findsNothing);
    expect(draft, findsNothing);
    expect(native.calls.skip(beforeReopen), ['status', 'load']);
    expect(mediaCalls, ['pickPocketPhoto']);
    expect(native.archive, archive);
    await _unmount(tester);
    reopened.dispose();
  });

  test('Controller rejects absent, stale, changed or wider photo authority without fallback; text grant remains independent', () async {
    final pocket = await open();
    addTearDown(pocket.dispose);
    final photo = await preparePocketPhoto(_png(width: 4, height: 3));
    final replaced = await preparePocketPhoto(_png(width: 4, height: 3, red: 200));
    final clone = PocketPhoto.fromJson(photo.toJson());
    expect(replaced.base64, isNot(photo.base64));
    expect(clone.base64, photo.base64);
    expect(clone, isNot(same(photo)));
    final stale = pocket.confirmationEpoch;
    await pocket.stop();
    final epoch = pocket.confirmationEpoch;
    expect(epoch, isNot(stale));
    final before = native.calls.length;

    expect(await pocket.send(_question, once: true, photo: photo,
      externalEpoch: epoch, confirmedText: _question, confirmedPhoto: photo), isFalse);
    expect(await pocket.send(_question, once: true, photo: photo,
      confirmExternal: true, externalEpoch: stale,
      confirmedText: _question, confirmedPhoto: photo), isFalse);
    expect(await pocket.send(_question, once: true, photo: photo,
      confirmExternal: true, externalEpoch: epoch,
      confirmedText: _question), isFalse);
    expect(await pocket.send(_question, once: true, photo: replaced,
      confirmExternal: true, externalEpoch: epoch,
      confirmedText: _question, confirmedPhoto: photo), isFalse);
    expect(await pocket.send(_question, once: true, photo: clone,
      confirmExternal: true, externalEpoch: epoch,
      confirmedText: _question, confirmedPhoto: photo), isFalse);
    expect(await pocket.send(_question, once: true, photo: photo,
      confirmExternal: true, externalEpoch: epoch,
      confirmedText: _textQuestion, confirmedPhoto: photo), isFalse);
    expect(await pocket.send(_question, photo: photo,
      confirmExternal: true, externalEpoch: epoch,
      confirmedText: _question, confirmedPhoto: photo), isFalse);
    expect(await pocket.send(_question, once: true, photo: photo,
      confirmExternal: true, externalEpoch: epoch, includeContext: true,
      confirmedText: _question, confirmedPhoto: photo), isFalse);
    expect(native.calls.skip(before), isEmpty);
    expect(native.textRequests, isEmpty);
    expect(native.photoRequests, isEmpty);
    expect(native.version, 0);
    expect(pocket.turns, isEmpty);

    expect(await pocket.send(_question, once: true, photo: photo,
      confirmExternal: true, externalEpoch: epoch,
      confirmedText: _question, confirmedPhoto: photo), isTrue);
    expect(native.calls.skip(before), ['chatPhoto']);
    expect(pocket.needsConfirmation, isTrue,
      reason: 'a one-shot photo approval must not grant ordinary text');
    expect(pocket.savedTurnCount, 0);
    expect(native.archive, isEmpty);
    final rotated = pocket.confirmationEpoch;
    expect(rotated, isNot(epoch));
    expect(await pocket.send(_question, once: true, photo: photo,
      confirmExternal: true, externalEpoch: epoch,
      confirmedText: _question, confirmedPhoto: photo), isFalse);
    expect(await pocket.send(_textQuestion, externalEpoch: rotated), isFalse);
    expect(await pocket.send(_textQuestion, confirmExternal: true,
      externalEpoch: epoch, confirmedText: _textQuestion), isFalse);
    expect(native.calls.skip(before), ['chatPhoto']);
    expect(native.textRequests, isEmpty);

    native.nextTextReply = _textReply;
    now = now.add(const Duration(seconds: 1));
    await _sendText(pocket, _textQuestion);
    expect(native.calls.skip(before), ['chatPhoto', 'chat', 'commit']);
    expect(pocket.needsConfirmation, isFalse);
    expect(pocket.savedTurnCount, 1);
    expect(pocket.canIncludeRecentContext, isTrue);
    final textRequest = native.textRequests.single;
    expect(textRequest['includeContext'], isFalse);
    final messages = textRequest['messages'] as List;
    expect(messages, hasLength(2));
    expect(messages.last, {'role': 'user', 'content': _textQuestion});
    final rows = (jsonDecode(native.archive) as Map)['turns'] as List;
    expect(rows, hasLength(1));
    expect((rows.single as Map)['user'], _textQuestion);
    expect((rows.single as Map)['assistant'], _textReply);
    for (final marker in [_question, _photoReply, photo.base64, 'userPhoto']) {
      expect(native.archive, isNot(contains(marker)));
      expect(jsonEncode(textRequest), isNot(contains(marker)));
    }
    // A pre-existing ordinary-text permission does not approve another photo.
    expect(await pocket.send(_question, once: true, photo: replaced,
      externalEpoch: pocket.confirmationEpoch, confirmedText: _question,
      confirmedPhoto: replaced), isFalse);
    expect(native.calls.skip(before), ['chatPhoto', 'chat', 'commit']);
    expect(native.photoRequests, hasLength(1));
  });
}
