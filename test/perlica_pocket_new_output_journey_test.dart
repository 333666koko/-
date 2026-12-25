import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_builtin_reply_stickers.dart';
import 'package:luna/perlica/pocket_bridge.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_persona.dart';
import 'package:luna/perlica/pocket_private_draft.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/services/luna_voice.dart';
import 'package:luna/src/rust/frb_generated.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';
import 'package:luna/widgets/luna_cute_controls.dart';
import 'package:luna/widgets/luna_chat_feed.dart';

// These tests use the real PocketChat and controller, but replace only the
// native boundary with deterministic in-memory channels.  No provider, device,
// filesystem, or network is touched.
const _pocketChannel = MethodChannel(PerlicaPocketBridge.channelName);
const _voiceChannel = MethodChannel('com.luna.luna/voice');
const _revision = 'new-output-r1';

final _scope = find.byKey(PocketChat.sendScopeKey);
final _send = find.byKey(LiquidGlassInputBar.sendButtonKey);
final _field = find.descendant(
  of: find.byType(LiquidGlassInputBar),
  matching: find.byType(TextField),
);
final _confirm = find.byKey(PocketChat.confirmExternalKey);
final _cancel = find.byKey(PocketChat.cancelExternalKey);

class _NativeOutputFixture {
  _NativeOutputFixture({this.reply = '普通回复'})
      : archive = jsonEncode({
          'schema': 1,
          'epoch': 0,
          'mind': {'schema': 1, 'scope': 'perlica-private-mobile-v1', 'feedback': []},
          'turns': <Object?>[],
        });

  String reply;
  String archive;
  int version = 0;
  String? privateDraftText;
  String? privateDraftToken;
  int privateDraftSequence = 0;
  final requests = <Map<Object?, Object?>>[];
  final draftMethods = <String>[];

  Future<Object?> handle(MethodCall call) async {
    if (call.method == 'status') {
      return <String, Object?>{
        'configured': true,
        'provider': '离线合成服务商',
        'endpoint': 'https://pocket-output.invalid/v1/chat/completions',
        'model': 'synthetic-output-model',
        'revision': _revision,
        'history': true,
        'recall': true,
        'initiative': false,
      };
    }
    final args = call.arguments as Map<Object?, Object?>;
    expect(args['revision'], _revision);
    switch (call.method) {
      case 'load':
        return {'version': version, 'data': archive};
      case 'commit':
        expect(args['version'], version);
        archive = args['data']! as String;
        return {'version': ++version};
      case 'chat':
        requests.add(args);
        return {'id': args['id'], 'text': reply};
      case 'privateDraft':
        draftMethods.add(call.method);
        return {
          'text': privateDraftText ?? '',
          'token': privateDraftToken ?? '',
        };
      case 'privateDraftToken':
        draftMethods.add(call.method);
        return {'token': privateDraftToken ?? ''};
      case 'savePrivateDraft':
        draftMethods.add(call.method);
        expect(args['consent'], true);
        expect(args['previousToken'], privateDraftToken ?? '');
        privateDraftText = args['text']! as String;
        privateDraftToken = 'draft-${++privateDraftSequence}';
        return {'token': privateDraftToken};
      case 'clearPrivateDraft':
        draftMethods.add(call.method);
        final token = args['token'];
        final cleared = token == privateDraftToken;
        if (cleared) {
          privateDraftText = null;
          privateDraftToken = null;
        }
        return {'cleared': cleared};
      default:
        fail('unexpected Pocket native method: ${call.method}');
    }
  }
}

const _voiceConfig = VoiceConfig(
  'https://pocket-output-speech.invalid/v1',
  'synthetic-tts-key',
  'synthetic-tts',
  'unused-stt',
  {PocketRole.id: (voice: 'synthetic-pocket-voice', speed: 1.0)},
);

class _SyntheticOutputVoiceApi extends Fake implements RustLibApi {
  final requests = <({String base, String model, String voice, double speed, String text})>[];
  final audio = Completer<Uint8List>();

  @override
  Future<Uint8List> crateApiVoiceSynthesizeVoice({
    required String base,
    required String key,
    required String model,
    required String voice,
    required double speed,
    required String text,
  }) {
    requests.add((base: base, model: model, voice: voice, speed: speed, text: text));
    return audio.future;
  }
}

Future<PerlicaPocketController> _mount(
  WidgetTester tester,
  _NativeOutputFixture native,
) async {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(500, 950);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  final controller = PerlicaPocketController();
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

Future<void> _chooseScope(WidgetTester tester, String label) async {
  await tester.tap(_scope);
  await tester.pumpAndSettle();
  final choice = find.text(label);
  expect(choice, findsOneWidget);
  await tester.tap(choice);
  await tester.pumpAndSettle();
}

Future<void> _typeAndSend(WidgetTester tester, String text) async {
  await tester.enterText(_field, text);
  await tester.pumpAndSettle();
  await tester.tap(_send);
  await tester.pumpAndSettle();
}

Future<void> _unmount(WidgetTester tester) async {
  dismissLunaToast();
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

Future<void> _tapMoreAction(WidgetTester tester, String label) async {
  await tester.tap(find.bySemanticsLabel('更多'));
  await tester.pumpAndSettle();
  final action = find.text(label);
  expect(action, findsOneWidget);
  // The native menu is a LunaPrismSnapSheet whose choices live in a primary
  // SingleChildScrollView.  Lower rows (draft actions in particular) can be
  // present in the tree but outside the sheet viewport, so make the actual
  // target visible before tapping it.
  await tester.ensureVisible(action);
  await tester.pumpAndSettle();
  await tester.tap(action);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    // Each test installs its own fixture handler below.
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(_pocketChannel, null);
    messenger.setMockMethodCallHandler(_voiceChannel, null);
  });

  testWidgets(
    'sticker output: one-shot consent adds only exact system rule and parses a valid final marker',
    (tester) async {
      final native = _NativeOutputFixture(reply: '收到啦，先把对白收短。\n[[贴纸:微笑]]');
      messenger.setMockMethodCallHandler(_pocketChannel, native.handle);
      final controller = await _mount(tester, native);

      await _chooseScope(tester, '仅本次 · 可回内置表情');
      await _typeAndSend(tester, '请给我一句短对白。');
      expect(find.text('仅本次外发确认'), findsOneWidget);
      // Canceling this offline confirmation does not invoke the model and keeps
      // the exact composer draft for an explicit retry.
      await tester.tap(_cancel);
      await tester.pumpAndSettle();
      expect(native.requests, isEmpty);
      expect(tester.widget<TextField>(_field).controller!.text, '请给我一句短对白。');

      await tester.tap(_send);
      await tester.pumpAndSettle();
      await tester.tap(_confirm);
      await tester.pumpAndSettle();
      expect(native.requests, hasLength(1));
      final messages = (native.requests.single['messages']! as List)
          .cast<Map<Object?, Object?>>();
      expect(messages, hasLength(2));
      final baseline = PocketPersona.messages(
        question: '请给我一句短对白。',
        context: const [],
        once: true,
        plain: false,
        now: DateTime.now(),
      ).first['content']!;
      expect(messages.first['role'], 'system');
      expect(
        messages.first['content'],
        '$baseline\n${pocketBuiltInReplyStickers.promptInstruction}',
      );
      expect(messages.last, {'role': 'user', 'content': '请给我一句短对白。'});
      expect(messages.last['content'], isNot(contains('[[贴纸:')));

      expect(find.text('收到啦，先把对白收短。'), findsOneWidget);
      // The feed's sticker bubble is an in-memory Image.memory.  Query the
      // actual render widget rather than depending on the semantics owner
      // being enabled in this headless widget test.
      final turn = controller.turns.single;
      final stickerBubble = find.byKey(LunaChatFeed.aiBubbleKey('${turn.id}:assistant'));
      expect(stickerBubble, findsOneWidget);
      final stickerImage = find.descendant(
        of: stickerBubble,
        matching: find.byWidgetPredicate((widget) =>
            widget is Image && widget.image is MemoryImage),
      );
      expect(stickerImage, findsOneWidget);
      expect((tester.widget<Image>(stickerImage).image as MemoryImage).bytes, isNotEmpty);
      expect(
        (tester.widget<Image>(stickerImage).image as MemoryImage).bytes,
        orderedEquals(turn.assistantSticker!.png),
      );

      // The one-shot result is transient. Reopening must not recall its image,
      // and an ordinary send must render an un-authorized marker as plain text.
      await _unmount(tester);
      controller.dispose();
      final reopened = PerlicaPocketController();
      await reopened.initialize();
      addTearDown(reopened.dispose);
      expect(reopened.turns, isEmpty);
      expect(native.archive, isNot(contains('assistantSticker')));
      await tester.pumpWidget(MaterialApp(
        home: LunaThemeScope(
          resolved: LunaThemeResolver.resolve(
            LunaRustBridge.appearanceConfig.value,
            platformBrightness: Brightness.light,
          ),
          child: PocketChat(controller: reopened),
        ),
      ));
      await tester.pumpAndSettle();
      native.reply = '普通文本\n[[贴纸:微笑]]';
      await _typeAndSend(tester, '普通文本请求。');
      expect(find.text('首次外发确认'), findsOneWidget);
      await tester.tap(_confirm);
      await tester.pumpAndSettle();
      expect(reopened.turns.single.assistantSticker, isNull);
      expect(find.text('普通文本\n[[贴纸:微笑]]'), findsOneWidget);
      final ordinaryBubble = find.byKey(
        LunaChatFeed.aiBubbleKey('${reopened.turns.single.id}:assistant'),
      );
      expect(ordinaryBubble, findsOneWidget);
      expect(
        find.descendant(
          of: ordinaryBubble,
          matching: find.byWidgetPredicate((widget) =>
              widget is Image && widget.image is MemoryImage),
        ),
        findsNothing,
      );
      await _unmount(tester);
    },
  );

  testWidgets(
    'voice output: one-shot confirmation synthesizes the accepted text, while cancel and ordinary text stay silent',
    (tester) async {
      final native = _NativeOutputFixture(reply: '这是一次合成的文字回复。');
      messenger.setMockMethodCallHandler(_pocketChannel, native.handle);
      final api = _SyntheticOutputVoiceApi();
      final restoreRust = LunaRustBridge.useMockMemoryApi(api);
      final previousConfig = LunaVoice.config.value;
      final previousPlaying = LunaVoice.playing.value;
      final previousCall = LunaVoice.activeCall;
      LunaVoice.config.value = _voiceConfig;
      LunaVoice.playing.value = null;
      LunaVoice.activeCall = null;
      final playback = <List<int>>[];
      messenger.setMockMethodCallHandler(_voiceChannel, (call) async {
        expect(call.method, 'play');
        final args = call.arguments as Map<Object?, Object?>;
        playback.add(List<int>.of(args['wav']! as Uint8List));
        return true;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(_voiceChannel, null);
        LunaVoice.config.value = previousConfig;
        LunaVoice.playing.value = previousPlaying;
        LunaVoice.activeCall = previousCall;
        restoreRust();
      });

      final controller = await _mount(tester, native);
      await _chooseScope(tester, '仅本次 · 用语音回复');
      await _typeAndSend(tester, '请用一句话总结。');
      expect(find.text('仅本次外发确认'), findsOneWidget);
      expect(find.textContaining('本次额外授权语音合成'), findsOneWidget);
      await tester.tap(_cancel);
      await tester.pumpAndSettle();
      expect(native.requests, isEmpty);
      expect(api.requests, isEmpty);
      expect(playback, isEmpty);
      expect(tester.widget<TextField>(_field).controller!.text, '请用一句话总结。');

      await tester.tap(_send);
      await tester.pumpAndSettle();
      await tester.tap(_confirm);
      await tester.pumpAndSettle();
      expect(native.requests, hasLength(1));
      expect(api.requests, [
        (
          base: _voiceConfig.base,
          model: _voiceConfig.tts,
          voice: 'synthetic-pocket-voice',
          speed: 1.0,
          text: '这是一次合成的文字回复。',
        ),
      ]);
      expect(playback, isEmpty, reason: 'TTS playback waits for synthesis bytes');
      api.audio.complete(Uint8List.fromList([2, 4, 6, 8]));
      await tester.pumpAndSettle();
      expect(playback, [[2, 4, 6, 8]]);
      expect(api.requests, hasLength(1));

      // Voice scope is one-shot and resets. A normal text response never gets
      // routed into TTS, even though the same synthetic voice remains loaded.
      expect(find.descendant(of: _scope, matching: find.textContaining('标准发送')), findsOneWidget);
      expect(find.text('自动近两轮'), findsNothing);
      native.reply = '普通文本回复，不朗读。';
      await _typeAndSend(tester, '普通文本。');
      expect(find.text('首次外发确认'), findsOneWidget);
      await tester.tap(_confirm);
      await tester.pumpAndSettle();
      expect(find.text('普通文本回复，不朗读。'), findsOneWidget);
      expect(api.requests, hasLength(1));
      expect(playback, [[2, 4, 6, 8]]);
      await _unmount(tester);
    },
  );

  testWidgets(
    'private draft menu uses native CAS and restore never auto-sends',
    (tester) async {
      final native = _NativeOutputFixture();
      messenger.setMockMethodCallHandler(_pocketChannel, native.handle);
      await _mount(tester, native);
      const draft = '留在本机的草稿，不要自动发送。';
      await tester.enterText(_field, draft);
      await tester.pumpAndSettle();

      await _tapMoreAction(tester, '保留文字草稿');
      expect(find.text('保留文字草稿'), findsOneWidget);
      await tester.tap(find.byKey(PocketPrivateDraftDialogKeys.save));
      await tester.pumpAndSettle();
      expect(native.privateDraftText, draft);
      expect(native.privateDraftToken, 'draft-1');
      expect(native.draftMethods, ['privateDraftToken', 'savePrivateDraft']);
      expect(native.requests, isEmpty);

      await tester.enterText(_field, '当前编辑，稍后恢复旧草稿');
      await tester.pumpAndSettle();
      await _tapMoreAction(tester, '恢复已保留草稿');
      expect(find.text('恢复已保留草稿'), findsOneWidget);
      expect(find.byKey(PocketPrivateDraftDialogKeys.preview), findsOneWidget);
      await tester.tap(find.byKey(PocketPrivateDraftDialogKeys.restore));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(_field).controller!.text, draft);
      expect(native.draftMethods, [
        'privateDraftToken', 'savePrivateDraft', 'privateDraft', 'privateDraftToken',
      ]);
      expect(native.requests, isEmpty, reason: 'restoring a private draft must not send');

      await _tapMoreAction(tester, '删除已保留草稿');
      await tester.tap(find.byKey(PocketPrivateDraftDialogKeys.delete));
      await tester.pumpAndSettle();
      expect(native.privateDraftText, isNull);
      expect(native.privateDraftToken, isNull);
      expect(native.draftMethods, [
        'privateDraftToken', 'savePrivateDraft', 'privateDraft', 'privateDraftToken',
        'privateDraftToken', 'clearPrivateDraft',
      ]);
      expect(native.requests, isEmpty);
      await _unmount(tester);
    },
  );
}
