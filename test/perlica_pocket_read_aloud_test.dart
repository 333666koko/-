import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_read_aloud.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/services/luna_voice.dart';

VoiceConfig _config({String base = 'https://voice.example.invalid/prefix/v1/audio/speech/',
    String tts = 'fixture-tts', String voice = 'gentle'}) => VoiceConfig(
  base, 'fixture-secret', tts, '', {PocketRole.id: (voice: voice, speed: 1.0)},
);

class _Harness {
  _Harness({VoiceConfig? initial, bool missing = false}) {
    config = ValueNotifier(missing ? null : initial ?? _config());
    controller = PocketReadAloudController(
      config: config,
      playing: playing,
      synthesize: (snapshot, role, text) {
        requests.add((snapshot, role, text));
        final failure = synthesisFailure;
        if (failure != null) return Future<Uint8List>.error(failure);
        return synthesis.future;
      },
      play: (id, bytes) {
        played.add(Uint8List.fromList(bytes));
        playing.value = (id: id, progress: 0.0);
        return playback.future;
      },
      stopPlayback: () async {
        stops++;
        playing.value = null;
        if (!playback.isCompleted) playback.complete(false);
      },
      hasActiveCall: () => activeCall,
      notify: (_, text, _) => notices.add(text),
    );
  }

  static const reply = '  当前一条小佩回复\n第二行。';
  late final ValueNotifier<VoiceConfig?> config;
  final playing = ValueNotifier<({String id, double progress})?>(null);
  late final PocketReadAloudController controller;
  final requests = <(VoiceConfig, String, String)>[];
  final played = <Uint8List>[];
  final notices = <String>[];
  final navigator = GlobalKey<NavigatorState>();
  final synthesis = Completer<Uint8List>();
  final playback = Completer<bool>();
  Object? synthesisFailure;
  int stops = 0;
  bool activeCall = false;
  bool rowValid = true;
  bool visible = true;
  Future<PocketReadAloudResult>? result;

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigator,
      home: Builder(builder: (context) => Scaffold(body: Column(children: [
        const Text('较早的其他聊天'),
        TextButton(
          onPressed: () { result = controller.request(context, text: reply,
            isCurrent: () => visible && context.mounted,
            rowStillValid: () => rowValid,
          ); },
          child: const Text('选中这条回复并朗读'),
        ),
      ]))),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> start(WidgetTester tester) async {
    await tester.tap(find.text('选中这条回复并朗读'));
    await tester.pumpAndSettle();
  }

  Future<void> confirm(WidgetTester tester) async {
    await tester.tap(find.byKey(PocketReadAloudController.confirmKey));
    await tester.pumpAndSettle();
  }

  Future<void> close(WidgetTester tester) async {
    controller.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    config.dispose();
    playing.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('disclosures follow the existing native speech routes and reject unsafe input', () {
    for (final entry in <String, String>{
      'https://voice.example.invalid': 'https://voice.example.invalid/v1/audio/speech',
      'https://voice.example.invalid/prefix/v1/audio/speech/': 'https://voice.example.invalid/prefix/v1/audio/speech',
      'https://voice.example.invalid/prefix/v1/audio/transcriptions/': 'https://voice.example.invalid/prefix/v1/audio/speech',
      'https://voice.example.invalid/prefix/v1/models': 'https://voice.example.invalid/prefix/v1/audio/speech',
      'https://api.deepseek.com/v1/': 'https://api.deepseek.com/v1/tools/tts',
      'https://dashscope.aliyuncs.com/v1/': 'https://dashscope.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation',
      'https://openspeech.bytedance.com/v1/': 'https://openspeech.bytedance.com/api/v3/tts/unidirectional/sse',
      'https://api.minimaxi.com/v1/': 'https://api.minimaxi.com/v1/t2a_v2',
      'https://api.elevenlabs.io/v1/': 'https://api.elevenlabs.io/v1/text-to-speech/gentle?output_format=pcm_24000',
      'https://api.breeze.blue/v1/': 'https://api.breeze.blue/v1/text-to-speech/gentle?output_format=pcm_24000',
      'https://api.deepseek.com.example.invalid': 'https://api.deepseek.com.example.invalid/v1/audio/speech',
    }.entries) {
      expect(PocketReadAloudTarget.fromConfig(_config(base: entry.key))?.endpoint, entry.value);
    }
    final deepSeek = PocketReadAloudTarget.fromConfig(_config(base: 'https://api.deepseek.com', tts: ''))!;
    expect(deepSeek.model, contains('不发送模型 ID'));
    for (final base in [
      'https://user:secret@voice.example.invalid/v1',
      'https://voice.example.invalid/v1?key=secret',
      'http://voice.example.invalid/v1',
      'https://voice.example.invalid/#secret',
    ]) {
      expect(PocketReadAloudTarget.fromConfig(_config(base: base)), isNull);
    }
    expect(PocketReadAloudTarget.fromConfig(_config(tts: '')), isNull);
    expect(PocketReadAloudTarget.fromConfig(null), isNull);
  });

  testWidgets('confirmation sends only exact selected text and only once', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final h = _Harness();
    await h.mount(tester);
    await h.start(tester);
    expect(h.requests, isEmpty);
    expect(find.text('语音合成服务：https://voice.example.invalid/prefix/v1/audio/speech'), findsOneWidget);
    expect(find.text('合成模型：fixture-tts'), findsOneWidget);
    expect(find.textContaining('fixture-secret'), findsNothing);
    expect(tester.widget<Text>(find.byKey(PocketReadAloudController.textKey)).data, _Harness.reply);
    await h.confirm(tester);
    expect(h.requests, hasLength(1));
    expect(h.requests.single.$2, PocketRole.id);
    expect(h.requests.single.$3, _Harness.reply);
    expect(h.requests.single.$1.base, h.config.value!.base);
    expect(h.played, isEmpty);
    h.synthesis.complete(Uint8List.fromList([1, 2, 3, 4]));
    await tester.pumpAndSettle();
    expect(h.played, [Uint8List.fromList([1, 2, 3, 4])]);
    h.playing.value = null;
    h.playback.complete(true);
    await tester.pumpAndSettle();
    expect(await h.result, PocketReadAloudResult.played);
    expect(h.controller.busy, false);
    expect(h.requests, hasLength(1));
    await h.close(tester);
  });

  testWidgets('cancel and missing configuration never synthesize', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final h = _Harness(missing: true);
    await h.mount(tester);
    await h.start(tester);
    expect(await h.result, PocketReadAloudResult.notConfigured);
    expect(h.notices.single, contains('未配置'));
    h.config.value = _config();
    await h.start(tester);
    await tester.tap(find.byKey(PocketReadAloudController.cancelKey));
    await tester.pumpAndSettle();
    expect(await h.result, PocketReadAloudResult.cancelled);
    expect(h.requests, isEmpty);
    expect(h.played, isEmpty);
    await h.close(tester);
  });

  for (final hazard in ['config', 'foreground', 'row', 'route']) {
    testWidgets('$hazard change during confirmation revokes even after restoration', (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final h = _Harness();
      await h.mount(tester);
      await h.start(tester);
      switch (hazard) {
        case 'config':
          final before = h.config.value;
          h.config.value = _config(tts: 'replacement');
          h.config.value = before;
        case 'foreground':
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        case 'row':
          h.rowValid = false;
          h.controller.checkSource();
          h.rowValid = true;
        case 'route':
          unawaited(h.navigator.currentState!.push(MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('覆盖确认')),
          )));
          await tester.pumpAndSettle();
          h.navigator.currentState!.pop();
      }
      await tester.pumpAndSettle();
      expect(await h.result, PocketReadAloudResult.cancelled);
      expect(h.requests, isEmpty);
      expect(h.played, isEmpty);
      expect(find.byKey(PocketReadAloudController.confirmKey), findsNothing);
      await h.close(tester);
    });
    testWidgets('$hazard change during synthesis never plays the late response', (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final h = _Harness();
      await h.mount(tester);
      await h.start(tester);
      await h.confirm(tester);
      expect(h.requests, hasLength(1));
      switch (hazard) {
        case 'config':
          final before = h.config.value;
          h.config.value = _config(tts: 'replacement');
          h.config.value = before;
        case 'foreground':
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        case 'row':
          h.rowValid = false;
          h.controller.checkSource();
          h.rowValid = true;
        case 'route':
          unawaited(h.navigator.currentState!.push(MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('离开回复')),
          )));
          await tester.pumpAndSettle();
          h.navigator.currentState!.pop();
      }
      await tester.pumpAndSettle();
      h.synthesis.complete(Uint8List.fromList([1, 2]));
      await tester.pumpAndSettle();
      expect(await h.result, PocketReadAloudResult.cancelled);
      expect(h.requests, hasLength(1));
      expect(h.played, isEmpty);
      await h.close(tester);
    });
  }

  testWidgets('stop revokes only owned audio, disposal drops pending response', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final h = _Harness();
    await h.mount(tester);
    await h.start(tester);
    await h.confirm(tester);
    h.synthesis.complete(Uint8List.fromList([1, 2]));
    await tester.pumpAndSettle();
    expect(h.played, hasLength(1));
    h.controller.stop();
    await tester.pumpAndSettle();
    expect(h.stops, 1);
    expect(await h.result, PocketReadAloudResult.cancelled);
    h.playing.value = (id: 'other-luna-clip', progress: 0.0);
    h.controller.stop();
    expect(h.stops, 1);
    await h.close(tester);

    final next = _Harness();
    await next.mount(tester);
    await next.start(tester);
    await next.confirm(tester);
    next.controller.dispose();
    next.synthesis.complete(Uint8List.fromList([1, 2]));
    await tester.pumpAndSettle();
    expect(await next.result, PocketReadAloudResult.cancelled);
    expect(next.played, isEmpty);
    await next.close(tester);
  });

  testWidgets('failed synthesis is not retried or disclosed through raw error', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final h = _Harness()..synthesisFailure = StateError('fixture-secret');
    await h.mount(tester);
    await h.start(tester);
    await h.confirm(tester);
    expect(await h.result, PocketReadAloudResult.synthesisFailed);
    expect(h.requests, hasLength(1));
    expect(h.played, isEmpty);
    expect(h.notices.single, isNot(contains('fixture-secret')));
    await h.close(tester);
  });
}
