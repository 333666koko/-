import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show Endian;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/models/luna_chat_models.dart';
import 'package:luna/perlica/pocket_voice_clip.dart';
import 'package:luna/services/luna_voice.dart';
import 'package:luna/widgets/luna_voice_widgets.dart';

// Synthetic nonuniform PCM with the same header as LunaRecorder.wav().
Uint8List _wav(int pcmBytes) {
  final bytes = Uint8List(PocketVoiceClip.headerBytes + pcmBytes);
  bytes.setAll(0, 'RIFF'.codeUnits);
  bytes.setAll(8, 'WAVEfmt '.codeUnits);
  bytes.setAll(36, 'data'.codeUnits);
  final data = ByteData.sublistView(bytes)
    ..setUint32(4, bytes.length - 8, Endian.little)
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, 16000, Endian.little)
    ..setUint32(28, 32000, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little)
    ..setUint32(40, pcmBytes, Endian.little);
  for (var i = PocketVoiceClip.headerBytes; i + 1 < bytes.length; i += 2) {
    data.setInt16(i, (i * 97) % 32768 - 16384, Endian.little);
  }
  return bytes;
}

void main() {
  test('a recording survives complete JSON roundtrip as immutable audio', () {
    final original = _wav(32000);
    final expected = Uint8List.fromList(original);
    final clip = PocketVoiceClip.fromWav(original);
    original[0] = 0;
    expect(clip.duration, const Duration(seconds: 1));
    expect(clip.wav, orderedEquals(expected));
    expect(() => clip.wav[0] = 0, throwsUnsupportedError);
    expect(() => clip.wav.buffer.asUint8List()[0] = 0, throwsUnsupportedError);
    final json = clip.toJson();
    expect(json.keys, orderedEquals(['wav']));
    final restored = PocketVoiceClip.fromJson(jsonDecode(jsonEncode(json)));
    expect(restored.wav, orderedEquals(expected));
    expect(restored.toJson(), json);
    expect(VoiceWave.parse(restored.wav).seconds, 1);
    expect(VoiceWave.parse(restored.wav).peaks.any((p) => p > 0), isTrue);
  });

  test('empty, partial and oversized sample data cannot become clips', () {
    for (final bytes in [
      Uint8List(0),
      Uint8List(43),
      _wav(0),
      _wav(1),
      _wav(PocketVoiceClip.minPcmBytes - 2),
      _wav(PocketVoiceClip.minPcmBytes + 1),
      _wav(PocketVoiceClip.maxWavBytes - PocketVoiceClip.headerBytes + 2),
    ]) {
      expect(() => PocketVoiceClip.fromWav(bytes), throwsFormatException);
    }
    final maximum = _wav(
      PocketVoiceClip.maxWavBytes - PocketVoiceClip.headerBytes,
    );
    final clip = PocketVoiceClip.fromWav(maximum);
    expect(clip.wav.length, PocketVoiceClip.maxWavBytes);
    expect(PocketVoiceClip.fromJson(clip.toJson()).wav, orderedEquals(maximum));
    final minimum = PocketVoiceClip.fromWav(_wav(PocketVoiceClip.minPcmBytes));
    expect(minimum.duration, const Duration(milliseconds: 300));
  });

  test('all canonical WAV header fields must agree with actual contents', () {
    const pcmBytes = 9600;
    final badFields = <void Function(Uint8List, ByteData)>[
      (bytes, _) => bytes.setAll(0, 'RIFX'.codeUnits),
      (_, data) => data.setUint32(4, pcmBytes + 34, Endian.little),
      (bytes, _) => bytes.setAll(8, 'WAVX'.codeUnits),
      (bytes, _) => bytes.setAll(12, 'JUNK'.codeUnits),
      (_, data) => data.setUint32(16, 18, Endian.little),
      (_, data) => data.setUint16(20, 3, Endian.little),
      (_, data) => data.setUint16(22, 2, Endian.little),
      (_, data) => data.setUint32(24, 44100, Endian.little),
      (_, data) => data.setUint32(28, 16000, Endian.little),
      (_, data) => data.setUint16(32, 1, Endian.little),
      (_, data) => data.setUint16(34, 8, Endian.little),
      (bytes, _) => bytes.setAll(36, 'LIST'.codeUnits),
      (_, data) => data.setUint32(40, 0, Endian.little),
      (_, data) => data.setUint32(40, 9598, Endian.little),
      (_, data) => data.setUint32(40, 0xffffffff, Endian.little),
    ];
    for (final alter in badFields) {
      final bytes = _wav(pcmBytes);
      alter(bytes, ByteData.sublistView(bytes));
      expect(() => PocketVoiceClip.fromWav(bytes), throwsFormatException);
    }
    final extra = Uint8List(44 + pcmBytes + 2)..setAll(0, _wav(pcmBytes));
    // Even with corrected RIFF size, bytes beyond the declared data fail.
    ByteData.sublistView(extra).setUint32(4, extra.length - 8, Endian.little);
    expect(() => PocketVoiceClip.fromWav(extra), throwsFormatException);
  });

  test('archive accepts only bounded canonical base64, no paths or extra keys', () {
    final wav = _wav(9600);
    final encoded = base64Encode(wav);
    for (final raw in <Object?>[
      null,
      encoded,
      {'path': '/somewhere/voice.wav'},
      {'wav': encoded, 'path': '/somewhere/voice.wav'},
      {'wav': [1, 2, 3]},
      {'wav': ''},
      {'wav': '!!!!'},
      {'wav': '${encoded.substring(0, 4)}\n${encoded.substring(4)}'},
      {'wav': base64Encode(Uint8List(46))},
      {'wav': base64Encode(Uint8List(PocketVoiceClip.maxWavBytes + 1))},
      {'wav': base64Encode(Uint8List(PocketVoiceClip.maxWavBytes + 6))},
    ]) {
      expect(() => PocketVoiceClip.fromJson(raw), throwsFormatException);
    }
    expect(PocketVoiceClip.fromJson({'wav': encoded}).wav, orderedEquals(wav));
  });

  test('in-memory clip is not a path or a text-only snapshot', () {
    final clip = PocketVoiceClip.fromWav(_wav(9600));
    final voice = LunaChatMessage(
      id: 'voice',
      sender: LunaMessageSender.user,
      text: '语音中的转写文字',
      inMemoryVoiceWav: clip.wav,
    );
    expect(voice.voicePath, isNull);
    expect(voice.hasVoice, isTrue);
    expect(voice.copyWith(text: '更正').inMemoryVoiceWav, same(clip.wav));
    const ai = LunaChatMessage(
      id: 'ai', sender: LunaMessageSender.ai, text: '回答',
    );
    const next = LunaChatMessage(
      id: 'next', sender: LunaMessageSender.user, text: '下一条',
    );
    expect(LunaChatMessage.snapshotBefore([voice, ai, next], 2), isNull);
  });

  testWidgets('memory bubble plays the exact WAV only on explicit tap', (tester) async {
    const channel = MethodChannel('com.luna.luna/voice');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final methods = <MethodCall>[];
    final played = Completer<bool>();
    messenger.setMockMethodCallHandler(channel, (method) async {
      methods.add(method);
      if (method.method == 'play') return played.future;
      if (method.method == 'stop') {
        played.complete(false);
        return null;
      }
      fail('Unexpected audio method: ${method.method}');
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      LunaVoice.playing.value = null;
    });
    final clip = PocketVoiceClip.fromWav(_wav(32000));
    final semantics = tester.ensureSemantics();
    try {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Center(
      child: VoiceBubble.memory(
        messageId: 'test:user',
        wav: clip.wav,
        text: '本机识别文字',
        style: const TextStyle(color: Colors.black),
      ),
    ))));
    await tester.pumpAndSettle();
    expect(methods, isEmpty);
    expect(find.text('1″'), findsOneWidget);
    expect(find.text('本机识别文字'), findsNothing);
    await tester.tap(find.bySemanticsLabel(RegExp('转文字')));
    await tester.pumpAndSettle();
    expect(find.text('本机识别文字'), findsOneWidget);
    expect(methods, isEmpty);
    await tester.tap(find.bySemanticsLabel(RegExp('播放语音')));
    await tester.pump();
    expect(methods.map((m) => m.method), orderedEquals(['play']));
    expect(methods.single.arguments['wav'], orderedEquals(clip.wav));
    expect(methods.single.arguments['speed'], 1.0);
    expect(LunaVoice.playing.value?.id, 'pocket-voice:test:user');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(methods.map((m) => m.method), orderedEquals(['play', 'stop']));
    expect(LunaVoice.playing.value, isNull);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('malformed in-memory audio does not offer a play action', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: VoiceBubble.memory(
      messageId: 'invalid',
      wav: Uint8List.fromList([1, 2, 3, 4]),
      text: '无效附件',
      style: const TextStyle(color: Colors.black),
    ))));
    await tester.pumpAndSettle();
    expect(find.text('语音不可用 · 无效附件'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('播放语音')), findsNothing);
    } finally {
      semantics.dispose();
    }
  });
}
