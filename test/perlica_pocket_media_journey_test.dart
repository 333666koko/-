import 'dart:convert';
import 'dart:typed_data' show Endian;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_stickers.dart';
import 'package:luna/perlica/pocket_voice_clip.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/services/luna_voice.dart';
import 'package:luna/src/rust/frb_generated.dart';
import 'package:luna/theme/luna_appearance.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/luna_cute_controls.dart';
import 'package:luna/widgets/luna_voice_widgets.dart';

// Real UI, controller and Dart bridge; only the Android channel and ASR API
// are synthetic. No filesystem, native microphone, credentials, or provider IO.
const _voiceChannel = MethodChannel('com.luna.luna/voice');
const _pocketChannel = MethodChannel(PerlicaPocketBridge.channelName);
const _voiceConfig = VoiceConfig(
  'https://media-asr.fixture.invalid/v1', 'synthetic-asr-secret',
  'fixture-tts', 'fixture-asr', {},
);
const _transcript = '窗前有一只纸鹤。';
const _oldText = '今天画了一座青色灯塔。';
const _oldReply = '灯塔可以再添一盏小灯。';
const _reply = '合成模型回执。';
const _pixel = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4lxLyHwAG0AK2KKWOEgAAAABJRU5ErkJggg==';

Uint8List _wav() {
  const pcmBytes = 32000;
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

class _AsrApi extends Fake implements RustLibApi {
  final recordings = <List<int>>[];

  @override
  Future<String> crateApiVoiceTranscribeVoice({
    required String base,
    required String key,
    required String model,
    required List<int> audio,
  }) async {
    recordings.add(List<int>.of(audio));
    expect(base, _voiceConfig.base);
    expect(key, _voiceConfig.key);
    expect(model, _voiceConfig.stt);
    expect(audio, orderedEquals(_wav()));
    return _transcript;
  }
}

class _AndroidPocket {
  final calls = <String>[];
  final requests = <Map<Object?, Object?>>[];
  final loads = <(int, String)>[];
  final commits = <int>[];
  String nextReply = _reply;
  String archive = '';
  int version = 0;
  static const revision = 'media-journey-r1';

  Map<String, Object?> get document =>
      jsonDecode(archive) as Map<String, Object?>;

  Future<Object?> handle(MethodCall call) async {
    calls.add(call.method);
    if (call.method == 'status') {
      expect(call.arguments, isNull);
      return <String, Object?>{
        'configured': true,
        'provider': 'media-journey-fixture',
        'endpoint': 'https://media-pocket.fixture.invalid/v1/chat/completions',
        'model': 'fixture-text',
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
        commits.add(version);
        archive = args['data']! as String;
        return {'version': ++version};
      case 'chat':
        requests.add(args);
        expect(args.keys, unorderedEquals([
          'revision', 'id', 'messages', 'includeContext', 'consent',
        ]));
        expect(args['consent'], isTrue);
        final messages = args['messages']! as List;
        for (final row in messages.cast<Map>()) {
          expect(row.keys, unorderedEquals(['role', 'content']));
          expect(row['content'], isA<String>());
        }
        expect((messages.first as Map)['role'], 'system');
        expect((messages.last as Map)['role'], 'user');
        if (args['includeContext'] != true) expect(messages, hasLength(2));
        return {'id': args['id'], 'text': nextReply};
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

// VoiceHold animates a busy spinner while consent is pending, so
// pumpAndSettle is only appropriate AFTER a cancellation or final delivery.
Future<void> _showDialog(WidgetTester tester, Finder title) async {
  for (var frame = 0; frame < 40 && !title.evaluate().isNotEmpty; frame++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  await tester.pump(const Duration(milliseconds: 500));
  expect(title.hitTestable(), findsOneWidget);
}

Future<void> _unmount(WidgetTester tester) async {
  dismissLunaToast();
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _AndroidPocket native;
  late DateTime now;

  setUp(() {
    native = _AndroidPocket();
    now = DateTime.now().subtract(const Duration(minutes: 4));
    messenger.setMockMethodCallHandler(_pocketChannel, native.handle);
  });
  tearDown(() => messenger.setMockMethodCallHandler(_pocketChannel, null));

  Future<PerlicaPocketController> open() async {
    final pocket = PerlicaPocketController(now: () => now);
    await pocket.initialize();
    expect(pocket.ready, isTrue, reason: pocket.status);
    expect(pocket.historyEnabled, isTrue);
    expect(pocket.recallEnabled, isTrue);
    return pocket;
  }

  testWidgets('Pocket private recording requires two consents, sends only transcript, and survives cold reopen as a playable WAV', (tester) async {
    final audio = _wav();
    final api = _AsrApi();
    final restore = LunaRustBridge.useMockMemoryApi(api);
    final oldConfig = LunaVoice.config.value;
    final oldAppearance = LunaRustBridge.appearanceConfig.value;
    final audioCalls = <MethodCall>[];
    final played = <Uint8List>[];
    messenger.setMockMethodCallHandler(_voiceChannel, (call) async {
      audioCalls.add(call);
      switch (call.method) {
        case 'permission':
          expect(call.arguments, isFalse);
          return true;
        case 'record':
          return null;
        case 'finish':
          return Uint8List.fromList(audio);
        case 'play':
          final args = call.arguments as Map;
          expect(args['speed'], 1.0);
          final wav = args['wav'] as Uint8List;
          played.add(wav);
          expect(wav, orderedEquals(audio));
          return true;
        case 'stop':
          return null;
        default:
          fail('Unexpected voice method: ${call.method}');
      }
    });
    LunaVoice.config.value = _voiceConfig;
    LunaRustBridge.appearanceConfig.value = lunaDefaultAppearance.copyWith(surfaceStyle: 'standard');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(500, 1080);
    final semantics = tester.ensureSemantics();
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      messenger.setMockMethodCallHandler(_voiceChannel, null);
      LunaVoice.playing.value = null;
      LunaVoice.config.value = oldConfig;
      LunaRustBridge.appearanceConfig.value = oldAppearance;
      restore();
    });

    try {
    final pocket = await open();
    // A readily available prior conversation makes the history-off check
    // meaningful even with history and recall enabled in the native status.
    native.nextReply = _oldReply;
    await _sendText(pocket, _oldText);
    native.nextReply = _reply;
    now = now.add(const Duration(seconds: 1));
    expect(pocket.canIncludeRecentContext, isTrue);
    expect(pocket.savedTurnCount, 1);
    final beforeArchive = native.archive;
    final beforeVersion = native.version;
    final beforeNativeCalls = native.calls.length;
    await _mount(tester, pocket);

    await tester.tap(find.byKey(const ValueKey('wave')));
    await tester.pumpAndSettle();
    expect(find.text('按住说话'), findsOneWidget);
    final gesture = await tester.startGesture(tester.getCenter(find.byType(VoiceHold)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('上滑取消 · 左滑试听'), findsOneWidget);
    expect(audioCalls.map((call) => call.method), ['permission', 'record']);
    await gesture.up();
    final recognizeDialog = find.text('允许发送录音做语音识别？');
    final textDialog = find.text('将转写发给小佩？');
    await _showDialog(tester, recognizeDialog);
    expect(find.textContaining('https://media-asr.fixture.invalid'), findsOneWidget);
    expect(find.textContaining('fixture-asr'), findsOneWidget);
    expect(find.textContaining('可能收费'), findsOneWidget);
    expect(api.recordings, isEmpty);
    expect(native.calls.skip(beforeNativeCalls), isEmpty);
    expect(textDialog, findsNothing);

    // Declining the recording upload must not call ASR or text chat, and must
    // leave a local draft so the SAME recording can be explicitly reconsidered.
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(api.recordings, isEmpty);
    expect(native.calls.skip(beforeNativeCalls), isEmpty);
    expect(native.archive, beforeArchive);
    expect(native.version, beforeVersion);
    expect(find.text('发送').hitTestable(), findsOneWidget);
    await tester.tap(find.text('发送'));
    await _showDialog(tester, recognizeDialog);
    expect(api.recordings, isEmpty);
    await tester.tap(find.text('允许识别'));
    await _showDialog(tester, textDialog);
    expect(api.recordings, hasLength(1));
    expect(api.recordings.single, orderedEquals(audio));
    expect(find.text(_transcript), findsOneWidget);
    expect(find.textContaining('不发送录音'), findsOneWidget);
    expect(find.textContaining('不会发送旧记录'), findsOneWidget);
    expect(native.calls.skip(beforeNativeCalls), isEmpty);

    // Recognition was authorized; sending its result is still a separate
    // decision. A second refusal neither commits nor invokes the text bridge.
    await tester.tap(find.byKey(PocketChat.cancelExternalKey));
    await tester.pumpAndSettle();
    expect(api.recordings, hasLength(1));
    expect(native.calls.skip(beforeNativeCalls), isEmpty);
    expect(native.archive, beforeArchive);
    expect(native.version, beforeVersion);
    expect(pocket.turns, hasLength(1));
    expect(find.byType(VoiceBubble), findsNothing);
    dismissLunaToast();
    await tester.pumpAndSettle();

    // No fresh microphone gesture or ASR upload may be needed for this retry.
    await tester.tap(find.text('发送'));
    await _showDialog(tester, textDialog);
    expect(recognizeDialog, findsNothing);
    expect(api.recordings, hasLength(1));
    expect(audioCalls.map((call) => call.method), ['permission', 'record', 'finish']);
    expect(native.calls.skip(beforeNativeCalls), isEmpty);
    await tester.tap(find.byKey(PocketChat.confirmExternalKey));
    await tester.pumpAndSettle();
    expect(native.calls.skip(beforeNativeCalls), ['chat', 'commit']);
    expect(api.recordings, hasLength(1));
    expect(native.requests, hasLength(2)); // one old text request, one voice transcript
    final request = native.requests.last;
    expect(request['includeContext'], isFalse);
    final messages = request['messages'] as List;
    expect(messages, hasLength(2));
    expect((messages.first as Map)['content'], contains('你是佩丽卡（小佩）'));
    expect(messages.last, {'role': 'user', 'content': _transcript});
    final envelope = jsonEncode(request);
    for (final marker in [_oldText, _oldReply, base64Encode(audio), _voiceConfig.key, 'userVoice', 'wav']) {
      expect(envelope, isNot(contains(marker)));
    }
    expect(native.commits.last, beforeVersion);
    expect(native.version, beforeVersion + 1);
    final doc = native.document;
    expect(doc['schema'], 2);
    expect((doc['mind'] as Map)['scope'], 'perlica-private-mobile-v1');
    final rows = doc['turns'] as List;
    expect(rows, hasLength(2));
    final row = rows.cast<Map>().singleWhere((r) => r['user'] == _transcript);
    expect(row['assistant'], _reply);
    expect(row['userVoice'], {'wav': base64Encode(audio)});
    expect(row.containsKey('userSticker'), isFalse);
    expect(pocket.turns.singleWhere((t) => t.user == _transcript).userVoice!.wav, orderedEquals(audio));
    expect(pocket.savedTurnCount, 2);
    expect(find.text(_reply), findsOneWidget);

    Future<void> verifyBubble() async {
      final bubble = find.byType(VoiceBubble);
      expect(bubble, findsOneWidget);
      final widget = tester.widget<VoiceBubble>(bubble);
      expect(widget.path, isNull);
      expect(widget.wav, orderedEquals(audio));
      expect(widget.text, _transcript);
      expect(find.descendant(of: bubble, matching: find.text('1″')).hitTestable(), findsOneWidget);
      expect(find.descendant(of: bubble, matching: find.text(_transcript)), findsNothing);
      final beforePlay = played.length;
      await tester.tap(find.descendant(of: bubble, matching: find.bySemanticsLabel(RegExp('转文字'))));
      await tester.pumpAndSettle();
      expect(find.descendant(of: bubble, matching: find.text(_transcript)), findsOneWidget);
      expect(played, hasLength(beforePlay));
      await tester.tap(find.descendant(of: bubble, matching: find.bySemanticsLabel(RegExp('播放语音'))));
      await tester.pumpAndSettle();
      expect(played, hasLength(beforePlay + 1));
      expect(played.last, orderedEquals(audio));
    }

    expect(played, isEmpty, reason: 'delivery must not autoplay the recording');
    await verifyBubble();
    await _unmount(tester);
    await pocket.pendingWrites;
    pocket.dispose();

    // Cold reopen against the very same mock native CAS archive, not the
    // controller snapshot. No re-recognition or text-model call on restore.
    final archivedBytes = native.archive;
    final archivedVersion = native.version;
    final beforeReopen = native.calls.length;
    final reopened = await open();
    expect(native.calls.skip(beforeReopen), ['status', 'load']);
    expect(native.loads.last, (archivedVersion, archivedBytes));
    expect(reopened.savedTurnCount, 2);
    expect(reopened.needsConfirmation, isTrue);
    expect(reopened.turns.singleWhere((t) => t.user == _transcript).userVoice!.wav, orderedEquals(audio));
    await _mount(tester, reopened);
    expect(played, hasLength(1), reason: 'reopened archive must not autoplay');
    await verifyBubble();
    expect(api.recordings, hasLength(1));
    expect(native.calls.skip(beforeReopen), ['status', 'load']);
    expect(native.archive, archivedBytes);
    await _unmount(tester);
    reopened.dispose();
    } finally {
      semantics.dispose();
    }
  });

  test('local Pocket stickers persist only the allowed PNG, never invoke a model or invent a reply', () async {
    final pocket = await open();
    final png = base64Decode(_pixel);
    final saved = PocketSticker.fromPng(id: 'saved-pixel', png: png);
    final once = PocketSticker.fromPng(id: 'once-pixel', png: png);
    expect(pocket.canSaveSticker, isTrue);
    final before = native.calls.length;
    expect(await pocket.sendSticker(saved), isTrue);
    expect(native.calls.skip(before), ['commit']);
    expect(native.version, 1);
    expect(native.document['schema'], 2);
    final row = (native.document['turns'] as List).single as Map;
    expect(row['user'], PocketSticker.localLabel);
    expect(row['assistant'], isEmpty);
    expect(row['userSticker'], {'id': saved.id, 'png': _pixel});
    expect(row.containsKey('userVoice'), isFalse);
    expect(pocket.turns.single.userSticker!.png, orderedEquals(png));
    final archive = native.archive;
    now = now.add(const Duration(seconds: 1));
    expect(await pocket.sendSticker(once, once: true), isTrue);
    expect(native.calls.skip(before), ['commit']);
    expect(native.archive, archive);
    expect(native.version, 1);
    expect(pocket.savedTurnCount, 1);
    expect(pocket.turns, hasLength(2));
    expect(pocket.turns.map((t) => t.userSticker!.id), [saved.id, once.id]);
    expect(pocket.turns.every((t) => t.assistant.isEmpty), isTrue);
    expect(pocket.evidence, isEmpty);
    expect(pocket.canIncludeRecentContext, isFalse);
    expect(pocket.canIncludeSavedContext, isFalse);
    expect(native.requests, isEmpty);
    pocket.dispose();

    final beforeReopen = native.calls.length;
    final reopened = await open();
    expect(native.calls.skip(beforeReopen), ['status', 'load']);
    expect(native.loads.last, (1, archive));
    final turn = reopened.turns.single;
    expect(turn.userSticker!.id, saved.id);
    expect(turn.userSticker!.png, orderedEquals(png));
    expect(turn.assistant, isEmpty);
    expect(reopened.evidence, isEmpty);
    expect(native.requests, isEmpty);
    reopened.dispose();
  });

  test('recent context is opt-in and sends only the two previewed text turns, excluding local stickers', () async {
    final pocket = await open();
    for (final text in ['甲色风车。', '乙色风铃。', '丙色纸船。']) {
      await _sendText(pocket, text);
      now = now.add(const Duration(seconds: 1));
    }
    expect(await pocket.sendSticker(PocketSticker.fromPng(id: 'recent-local', png: base64Decode(_pixel))), isTrue);
    const question = '我们接着聊吧。';
    final preview = pocket.recentContextPreview(question);
    expect(preview, hasLength(4));
    expect(preview.join('\n'), contains('乙色风铃。'));
    expect(preview.join('\n'), contains('丙色纸船。'));
    expect(preview.join('\n'), isNot(contains('甲色风车。')));
    expect(preview.join('\n'), isNot(contains(PocketSticker.localLabel)));
    final before = native.calls.length;
    expect(await pocket.send(question, confirmedRecentContext: preview), isFalse);
    expect(native.calls.skip(before), isEmpty);
    final disclosure = pocket.recentContextDisclosure(question)!;
    final activeDisclosure = pocket.recentContextDisclosure(question)!;
    expect(pocket.recentDisclosureStillCurrent(disclosure, question), isFalse,
        reason: 'A second preview may not replace the identity held by an open dialog.');
    expect(pocket.recentDisclosureStillCurrent(activeDisclosure, question), isTrue);
    pocket.discardRecentContextDisclosure(activeDisclosure);
    expect(pocket.recentDisclosureStillCurrent(disclosure, question), isFalse);
    final freshDisclosure = pocket.recentContextDisclosure(question)!;
    expect(await pocket.send(question,
      confirmExternal: true,
      externalEpoch: pocket.confirmationEpoch,
      confirmedText: question,
      confirmedRecentContext: freshDisclosure.rows.map((row) => row['text']!).toList(),
      confirmedRecentPreview: freshDisclosure,
      confirmedRecentContextEpoch: pocket.recentContextEpoch,
    ), isTrue);
    expect(native.calls.skip(before), ['chat', 'commit']);
    final request = native.requests.last;
    expect(request['includeContext'], isTrue);
    final messages = (request['messages']! as List).cast<Map>();
    expect(messages, hasLength(6));
    expect(messages.sublist(1, 5).map((m) => m['content']), orderedEquals(preview));
    expect(messages.last, {'role': 'user', 'content': question});
    expect(jsonEncode(request), isNot(contains(_pixel)));
    final replay = pocket.recentContextDisclosure(question)!;
    await pocket.withdraw(pocket.turns.firstWhere((turn) => turn.user == '乙色风铃。').id);
    final afterWithdrawal = native.calls.length;
    expect(await pocket.send(question, confirmExternal: true,
      externalEpoch: pocket.confirmationEpoch, confirmedText: question,
      confirmedRecentContext: replay.rows.map((row) => row['text']!).toList(),
      confirmedRecentContextEpoch: replay.epoch,
      confirmedRecentPreview: replay,
    ), isFalse);
    expect(native.calls.skip(afterWithdrawal), isEmpty);
    pocket.dispose();
  });

  test('recent disclosure is one-shot and withdrawal or setting revokes exact preview', () async {
    final pocket = await open();
    await _sendText(pocket, '乙色风铃。');
    await _sendText(pocket, '丙色纸船。');
    const question = '接着说';
    final preview = pocket.recentContextDisclosure(question)!;
    final before = native.calls.length;
    expect(await pocket.send(question, confirmExternal: true,
      externalEpoch: pocket.confirmationEpoch, confirmedText: question,
      confirmedRecentContext: preview.rows.map((row) => row['text']!).toList(),
      confirmedRecentContextEpoch: pocket.recentContextEpoch,
      confirmedRecentPreview: preview,
    ), isTrue);
    expect(native.calls.skip(before), ['chat', 'commit']);
    final stale = pocket.recentContextDisclosure(question)!;
    final onceMore = pocket.recentContextDisclosure(question)!;
    expect(pocket.recentDisclosureStillCurrent(stale, question), isFalse);
    expect(pocket.recentDisclosureStillCurrent(onceMore, question), isTrue);
    await pocket.setRecall(false);
    final afterRevoke = native.calls.length;
    expect(await pocket.send(question, confirmExternal: true,
      externalEpoch: pocket.confirmationEpoch, confirmedText: question,
      confirmedRecentContext: onceMore.rows.map((row) => row['text']!).toList(),
      confirmedRecentContextEpoch: pocket.recentContextEpoch,
      confirmedRecentPreview: onceMore,
    ), isFalse);
    expect(native.calls.skip(afterRevoke), isEmpty);
    pocket.dispose();
  });

  test('continuous recent session slides forward after each explicit success', () async {
    final pocket = await open();
    await _sendText(pocket, '较旧一轮');
    await _sendText(pocket, '最近一轮');
    const question = '自动近两轮';
    final firstPreview = pocket.recentContextDisclosure(question)!;
    final firstRows = firstPreview.rows.map((row) => row['text']!).toList();
    expect(await pocket.send(question, confirmExternal: true,
      externalEpoch: pocket.confirmationEpoch, confirmedText: question,
      confirmedRecentContext: firstRows,
      confirmedRecentContextEpoch: pocket.recentContextEpoch,
      confirmedRecentPreview: firstPreview,
    ), isTrue);
    expect(pocket.recentContextEpoch, greaterThan(firstPreview.epoch));

    const next = '下一轮继续';
    final nextPreview = pocket.recentContextDisclosure(next)!;
    expect(nextPreview.rows.map((row) => row['text']!).join('\n'), contains(question));
    final before = native.calls.length;
    expect(await pocket.send(next, confirmExternal: true,
      externalEpoch: pocket.confirmationEpoch, confirmedText: next,
      confirmedRecentContext: nextPreview.rows.map((row) => row['text']!).toList(),
      confirmedRecentContextEpoch: pocket.recentContextEpoch,
      confirmedRecentPreview: nextPreview,
    ), isTrue);
    expect(native.calls.skip(before), ['chat', 'commit']);
    final sent = (native.requests.last['messages']! as List).cast<Map>();
    expect(sent.skip(1).take(sent.length - 2).map((row) => row['content']),
      orderedEquals(nextPreview.rows.map((row) => row['text'])));
    pocket.dispose();
  });

  test('explicit recent session grant sends latest two rows and slides by identity', () async {
    final pocket = await open();
    await _sendText(pocket, '第一轮内容');
    await _sendText(pocket, '第二轮内容');
    final disclosure = pocket.recentSessionDisclosure();
    expect(disclosure, isNotNull);
    expect(disclosure!.rows, everyElement(isNot(contains('id'))));
    expect(disclosure.rows.map((row) => row.keys), everyElement(containsAll(<String>['role', 'text'])));
    final grant = pocket.grantRecentSession(disclosure);
    expect(grant, isNotNull);
    expect(pocket.recentSessionGrantIsCurrent(grant!), isTrue);
    final question = '自动接着说';
    final before = native.calls.length;
    expect(await pocket.send(question, recentSessionGrant: grant), isFalse);
    expect(native.calls.skip(before), isEmpty,
        reason: 'enabling the session does not itself approve a request');
    expect(await pocket.send(question, recentSessionGrant: grant,
      confirmExternal: true, externalEpoch: pocket.confirmationEpoch,
      confirmedText: question), isTrue, reason: 'status=${pocket.status}; grants=${pocket.recentSessionGrantIsCurrent(grant!)} epoch=${pocket.recentContextEpoch}');
    expect(native.requests.last['includeContext'], isTrue);
    expect(native.calls.skip(before), ['chat', 'commit']);
    final messages = (native.requests.last['messages']! as List).cast<Map>();
    expect(disclosure.rows.map((row) => row['role']), everyElement(isIn(['user', 'assistant'])));
    expect(messages.sublist(1, messages.length - 1).map((row) => row['content']),
      orderedEquals(disclosure.rows.map((row) => row['text'])));
    expect(pocket.recentSessionGrantIsCurrent(grant), isTrue,
        reason: 'stored ordinary success keeps the same session grant active');
    final nextRows = pocket.recentSessionQuestionRows(grant, '再接下一轮');
    expect(nextRows.map((row) => row['role']), ['user', 'assistant', 'user', 'assistant']);
    expect(nextRows.first['text'], endsWith('第二轮内容'));
    expect(nextRows[2]['text'], endsWith(question));
    pocket.dispose();
  });

  test('correction superseding an authorized recent source revokes the rolling grant', () async {
    final pocket = await open();
    await _sendText(pocket, '作品《晴塔》目标是保持轻快。');
    final disclosure = pocket.recentSessionDisclosure()!;
    final grant = pocket.grantRecentSession(disclosure)!;
    native.nextReply = '已收到更正。';
    const correction = '更正《晴塔》的目标，改为保持凝重。';
    expect(await pocket.send(correction, recentSessionGrant: grant,
      confirmExternal: true, externalEpoch: pocket.confirmationEpoch,
      confirmedText: correction), isTrue);
    expect(pocket.recentSessionGrantIsCurrent(grant), isFalse,
        reason: 'a correction must not roll a grant containing a superseded source');
    final fresh = pocket.recentSessionDisclosure();
    expect(fresh, isNotNull);
    expect(fresh!.rows.map((row) => row['text']).join('\n'), isNot(contains('保持轻快')));
    final before = native.calls.length;
    expect(await pocket.send('继续《晴塔》', recentSessionGrant: grant,
      confirmExternal: true, externalEpoch: pocket.confirmationEpoch,
      confirmedText: '继续《晴塔》'), isFalse);
    expect(native.calls.skip(before), isEmpty);
    pocket.dispose();
  });

  test('ordinary commit from another scope revokes an existing automatic grant', () async {
    final pocket = await open();
    await _sendText(pocket, '可供自动带入的来源。');
    final grant = pocket.grantRecentSession(pocket.recentSessionDisclosure()!)!;
    const ordinary = '不使用自动近期范围的普通消息。';
    await _sendText(pocket, ordinary);
    expect(pocket.recentSessionGrantIsCurrent(grant), isFalse);
    pocket.dispose();
  });

  test('recent grant expires while request is being admitted and makes no bridge call', () async {
    final pocket = await open();
    await _sendText(pocket, '等待中的近期来源。');
    final grant = pocket.grantRecentSession(pocket.recentSessionDisclosure()!)!;
    void ageBeforeBridge() {
      if (pocket.waitingForReply) now = now.add(const Duration(minutes: 11));
    }
    pocket.addListener(ageBeforeBridge);
    final before = native.calls.length;
    final commitsBefore = native.commits.length;
    const question = '这条在等待时过期';
    expect(await pocket.send(question, recentSessionGrant: grant,
      confirmExternal: true, externalEpoch: pocket.confirmationEpoch,
      confirmedText: question), isFalse);
    pocket.removeListener(ageBeforeBridge);
    expect(native.calls.skip(before), isEmpty);
    expect(native.commits.length, commitsBefore);
    expect(pocket.recentSessionGrantIsCurrent(grant), isFalse);
    pocket.dispose();
  });

  test('recent session grant cannot carry once or media and revokes on background/topic', () async {
    final pocket = await open();
    await _sendText(pocket, '可供自动带入的旧话');
    final disclosure = pocket.recentSessionDisclosure()!;
    final grant = pocket.grantRecentSession(disclosure)!;
    const question = '仅本次不应带入';
    final before = native.calls.length;
    expect(await pocket.send(question, recentSessionGrant: grant, once: true,
      confirmExternal: true, externalEpoch: pocket.confirmationEpoch,
      confirmedText: question), isFalse);
    expect(native.calls.skip(before), isEmpty);
    await pocket.background();
    await pocket.resume();
    expect(pocket.recentSessionGrantIsCurrent(grant), isFalse);
    final fresh = pocket.grantRecentSession(pocket.recentSessionDisclosure()!);
    expect(fresh, isNotNull);
    await pocket.newTopic();
    expect(pocket.recentSessionGrantIsCurrent(fresh!), isFalse);
    pocket.dispose();
  });

  test('cancelled automatic-recent consent disclosure cannot be replayed', () async {
    final pocket = await open();
    await _sendText(pocket, '给本会话提供一轮历史');
    final first = pocket.recentSessionDisclosure()!;
    expect(pocket.recentSessionDisclosureIsCurrent(first), isTrue);
    pocket.discardRecentSessionDisclosure(first);
    expect(pocket.recentSessionDisclosureIsCurrent(first), isFalse);
    expect(pocket.grantRecentSession(first), isNull);
    final fresh = pocket.recentSessionDisclosure()!;
    final grant = pocket.grantRecentSession(fresh)!;
    expect(pocket.grantRecentSession(fresh), isNull);
    expect(pocket.recentSessionGrantIsCurrent(grant), isTrue,
        reason: 'an old enable dialog cannot replace a live grant');
    pocket.dispose();
  });

  test('revocation during pending notification prevents automatic recent provider call', () async {
    final pocket = await open();
    await _sendText(pocket, '准备撤销的近期文字');
    final grant = pocket.grantRecentSession(pocket.recentSessionDisclosure()!)!;
    void revokeBeforeChat() {
      if (pocket.waitingForReply) pocket.revokeRecentSessionGrant(grant);
    }
    pocket.addListener(revokeBeforeChat);
    const text = '下一轮普通消息';
    final before = native.calls.length;
    expect(await pocket.send(text, recentSessionGrant: grant,
      confirmExternal: true, externalEpoch: pocket.confirmationEpoch,
      confirmedText: text), isFalse);
    expect(native.calls.skip(before), isEmpty);
    pocket.removeListener(revokeBeforeChat);
    pocket.dispose();
  });

  test('recent disclosure cannot be replayed after cancel/discard or broadened into saved history', () async {
    final pocket = await open();
    await _sendText(pocket, '今天画了一盏灯。');
    await _sendText(pocket, '后来又添一朵云。');
    const question = '接着刚才聊';
    final stale = pocket.recentContextDisclosure(question)!;
    pocket.discardRecentContextDisclosure(stale);
    final before = native.calls.length;
    expect(await pocket.send(question, confirmExternal: true,
      externalEpoch: pocket.confirmationEpoch, confirmedText: question,
      confirmedRecentContext: stale.rows.map((row) => row['text']!).toList(),
      confirmedRecentContextEpoch: pocket.recentContextEpoch,
      confirmedRecentPreview: stale,
    ), isFalse);
    expect(native.calls.skip(before), isEmpty);

    final fresh = pocket.recentContextDisclosure(question)!;
    final after = native.calls.length;
    expect(await pocket.send(question, includeContext: true,
      confirmExternal: true, externalEpoch: pocket.confirmationEpoch,
      confirmedText: question,
      confirmedRecentContext: fresh.rows.map((row) => row['text']!).toList(),
      confirmedRecentContextEpoch: fresh.epoch, confirmedRecentPreview: fresh,
    ), isFalse);
    expect(native.calls.skip(after), isEmpty);
    expect(pocket.recentDisclosureStillCurrent(fresh, question), isFalse);

    final regenerated = pocket.recentContextDisclosure(question)!;
    expect(pocket.recentDisclosureStillCurrent(regenerated, question), isTrue,
        reason: 'Issuing a new preview does not restore a previously cancelled disclosure nonce.');
    pocket.discardRecentContextDisclosure(regenerated);
    final revived = pocket.recentContextDisclosure(question)!;
    expect(pocket.recentDisclosureStillCurrent(revived, question), isTrue);
    pocket.dispose();
  });

  test('recent disclosure rejects draft edits and background owner changes', () async {
    final pocket = await open();
    await _sendText(pocket, '第一句普通话。');
    await _sendText(pocket, '第二句普通话。');
    const question = '沿用刚才的话题';
    final preview = pocket.recentContextDisclosure(question)!;
    final before = native.calls.length;
    expect(await pocket.send('$question。', confirmExternal: true,
      externalEpoch: pocket.confirmationEpoch, confirmedText: '$question。',
      confirmedRecentContext: preview.rows.map((row) => row['text']!).toList(),
      confirmedRecentContextEpoch: pocket.recentContextEpoch,
      confirmedRecentPreview: preview,
    ), isFalse);
    expect(native.calls.skip(before), isEmpty);
    final current = pocket.recentContextDisclosure(question)!;
    await pocket.background();
    await pocket.resume();
    final afterBackground = native.calls.length;
    expect(await pocket.send(question, confirmExternal: true,
      externalEpoch: pocket.confirmationEpoch, confirmedText: question,
      confirmedRecentContext: current.rows.map((row) => row['text']!).toList(),
      confirmedRecentContextEpoch: current.epoch,
      confirmedRecentPreview: current,
    ), isFalse);
    expect(native.calls.skip(afterBackground), isEmpty);
    pocket.dispose();
  });

  test('one-shot turn creates a hard barrier against recent and saved follow-up context', () async {
    final pocket = await open();
    await _sendText(pocket, '之前的普通回合。');
    const oneShot = '这轮仅本次，不纳入长期记录。';
    expect(await pocket.send(oneShot, once: true, confirmExternal: true,
      externalEpoch: pocket.confirmationEpoch, confirmedText: oneShot), isTrue);
    expect(pocket.turns.any((turn) => turn.user == oneShot), isTrue,
        reason: 'The ephemeral turn may remain visible until a fresh ordinary send, but it is not archived.');
    expect(native.archive, isNot(contains(oneShot)));
    const next = '接着刚才聊';
    expect(pocket.recentContextDisclosure(next), isNull);
    expect(pocket.savedContextPreview(next), isNull);
    pocket.dispose();
  });
}
