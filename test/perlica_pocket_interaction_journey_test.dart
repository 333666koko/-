import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/perlica/pocket_read_aloud.dart';
import 'package:luna/perlica/pocket_role.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/services/luna_voice.dart';
import 'package:luna/src/rust/frb_generated.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';
import 'package:luna/widgets/luna_action_capsule.dart';
import 'package:luna/widgets/luna_chat_feed.dart';
import 'package:luna/widgets/luna_cute_controls.dart';
import 'package:luna/widgets/luna_reply_excerpt.dart';

// The real chat page, controller, composer, and bridges run against synthetic
// Android/Rust boundaries. No provider, device, or filesystem is needed.
const _pocketChannel = MethodChannel(PerlicaPocketBridge.channelName);
const _voiceChannel = MethodChannel('com.luna.luna/voice');
const _textEndpoint = 'https://pocket-interaction.invalid/v1/chat/completions';
const _sourceId = 'local-quote-source-canary-3b2a';
const _otherId = 'local-unselected-source-canary-f98e';
const _oldUser = '月港石阶上有一枚蓝色纽扣。';
const _oldAssistant = '门廊里的钟响了两回。\n河面上浮起一盏纸灯。';
const _otherUser = '月港最后一班船会停在红砖码头。';
const _otherAssistant = '船尾挂着一面灰色小旗。';
const _question = '这一幕怎么改？\n请把对白写得更短。';
const _isolatedQuestion = '这一幕怎么改？\n请给我一句示例。';
const _newReply = '给这幕加一句简短对白。';

final _composer = find.byType(LiquidGlassInputBar);
final _field = find.descendant(of: _composer, matching: find.byType(TextField));
final _quotePreview = find.byKey(LiquidGlassInputBar.replyPreviewKey);
final _send = find.byKey(LiquidGlassInputBar.sendButtonKey);
final _confirmQuote = find.byKey(PocketChat.confirmExternalKey);
final _cancelQuote = find.byKey(PocketChat.cancelExternalKey);
final _quoteTitle = find.text('确认发送这段引用？');
final _quoteAction = find.byKey(LunaChatFeed.replyCapsuleKey);
final _readAction = find.byKey(LunaChatFeed.readAloudCapsuleKey);

class _NativePocket {
  _NativePocket(DateTime now, {String sourceUser = _oldUser}) {
    archive = jsonEncode({
      'schema': 1,
      'epoch': 0,
      'mind': {'schema': 1, 'scope': 'perlica-private-mobile-v1', 'feedback': []},
      'turns': [
        {
          'id': _sourceId,
          'user': sourceUser,
          'assistant': _oldAssistant,
          'at': now.subtract(const Duration(minutes: 2)).millisecondsSinceEpoch,
          'epoch': 0,
        },
        {
          'id': _otherId,
          'user': _otherUser,
          'assistant': _otherAssistant,
          'at': now.subtract(const Duration(minutes: 1)).millisecondsSinceEpoch,
          'epoch': 0,
        },
      ],
    });
  }

  static const revision = 'interaction-r1';
  String liveRevision = revision;
  bool recall = true;
  late String archive;
  int version = 2;
  final requests = <Map<Object?, Object?>>[];
  final commits = <String>[];
  Completer<String>? pendingReply;

  Future<Object?> handle(MethodCall call) async {
    if (call.method == 'status') {
      return <String, Object?>{
        'configured': true,
        'provider': '离线合成服务商',
        'endpoint': _textEndpoint,
        'model': 'synthetic-text',
        'revision': liveRevision,
        'history': true,
        'recall': recall,
        'initiative': false,
      };
    }
    final args = call.arguments as Map<Object?, Object?>;
    expect(args['revision'], liveRevision);
    switch (call.method) {
      case 'load':
        return {'version': version, 'data': archive};
      case 'commit':
        expect(args['version'], version);
        archive = args['data']! as String;
        commits.add(archive);
        return {'version': ++version};
      case 'chat':
        requests.add(args);
        if (pendingReply case final wait?) return {'id': args['id'], 'text': await wait.future};
        return {'id': args['id'], 'text': _newReply};
      case 'preferences':
        recall = args['recall']! as bool;
        liveRevision += '-prefs';
        return handle(const MethodCall('status'));
      default:
        fail('Unexpected Pocket native method: ${call.method}');
    }
  }
}

class _ObservedMind extends PerlicaPocketMind {
  final learned = <String>[];

  @override
  void onTurnCommitted(PocketTurn turn) {
    learned.add(turn.id);
    super.onTurnCommitted(turn);
  }
}

const _voiceConfig = VoiceConfig(
  'https://pocket-speech.invalid/v1',
  'not-a-real-tts-credential',
  'fixture-tts',
  'not-used-asr',
  {PocketRole.id: (voice: 'fixture-pocket-timbre', speed: 1.0)},
);

class _SyntheticVoiceApi extends Fake implements RustLibApi {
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

Finder _bubble({required bool assistant}) => find.byKey(
  assistant
      ? LunaChatFeed.aiBubbleKey('$_sourceId:assistant')
      : LunaChatFeed.userBubbleKey('$_sourceId:user'),
);

Future<void> _mount(WidgetTester tester, PerlicaPocketController pocket, {
  Widget Function()? settingsPageBuilder,
}) async {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(500, 950);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(MaterialApp(
    home: LunaThemeScope(
      resolved: LunaThemeResolver.resolve(
        LunaRustBridge.appearanceConfig.value,
        platformBrightness: Brightness.light,
      ),
      child: PocketChat(controller: pocket, settingsPageBuilder: settingsPageBuilder),
    ),
  ));
  await tester.pumpAndSettle();
}

Future<void> _unmount(WidgetTester tester) async {
  dismissLunaToast();
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

Future<void> _longPress(WidgetTester tester, {required bool assistant}) async {
  final bubble = _bubble(assistant: assistant);
  await tester.ensureVisible(bubble);
  await tester.pumpAndSettle();
  await tester.longPress(bubble);
  await tester.pumpAndSettle();
  expect(find.byType(LunaActionCapsule), findsOneWidget);
}

Future<void> _chooseQuote(WidgetTester tester, {required bool assistant}) async {
  await _longPress(tester, assistant: assistant);
  expect(_quoteAction.hitTestable(), findsOneWidget);
  // Select the entire message deliberately, independent of the default smart
  // highlight under the long-press point.
  await tester.tap(find.byKey(LunaChatFeed.selectAllCapsuleKey));
  await tester.pumpAndSettle();
  await tester.tap(_quoteAction);
  await tester.pumpAndSettle();
  expect(_quoteAction, findsNothing);
  expect(_quotePreview, findsOneWidget);
}

Future<void> _tapSend(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.tap(_send);
  await tester.pumpAndSettle();
}

String _draft(WidgetTester tester) => tester.widget<TextField>(_field).controller!.text;

void _expectQuoteDialog(String wireText) {
  expect(_quoteTitle.hitTestable(), findsOneWidget);
  final dialog = find.ancestor(of: _quoteTitle, matching: find.byType(Dialog));
  Finder inside(Finder target) => find.descendant(of: dialog, matching: target);
  expect(inside(find.text(wireText)), findsOneWidget);
  expect(inside(find.text(_question)), findsOneWidget);
  expect(inside(find.textContaining('不保存、不纳入学习')), findsOneWidget);
  for (final excluded in [_sourceId, _otherId, _otherUser, _otherAssistant]) {
    expect(inside(find.textContaining(excluded)), findsNothing);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _NativePocket native;
  late DateTime now;

  setUp(() {
    now = DateTime.now();
    native = _NativePocket(now);
    messenger.setMockMethodCallHandler(_pocketChannel, native.handle);
  });
  tearDown(() => messenger.setMockMethodCallHandler(_pocketChannel, null));

  Future<PerlicaPocketController> open({_ObservedMind? mind}) async {
    final pocket = PerlicaPocketController(now: () => now, mind: mind);
    addTearDown(pocket.dispose);
    await pocket.initialize();
    expect(pocket.ready, isTrue, reason: pocket.status);
    expect(pocket.savedTurnCount, 2);
    expect(pocket.recallEnabled, native.recall);
    return pocket;
  }

  for (final assistant in [false, true]) {
    final role = assistant ? 'assistant' : 'user';
    final original = assistant ? _oldAssistant : _oldUser;
    final wireText = '[引用·${assistant ? '助手草稿' : '用户原话'}] $original';

    testWidgets('Pocket $role quote: exact preview, one consented context, no archive or learning', (tester) async {
      final mind = _ObservedMind();
      final pocket = await open(mind: mind);
      expect(pocket.admissionFor(_question), PocketAdmission.ordinary);
      final beforeArchive = native.archive;
      final beforeVersion = native.version;
      expect(mind.learned, [_sourceId, _otherId]);
      await _mount(tester, pocket);
      await _chooseQuote(tester, assistant: assistant);

      final preview = find.descendant(of: _quotePreview, matching: find.byType(LunaReplyExcerpt));
      expect(tester.widget<LunaReplyExcerpt>(preview).source?.text, original);
      expect(find.descendant(
        of: _quotePreview,
        matching: find.text(original.replaceAll('\n', ' ')),
      ), findsOneWidget);

      await tester.enterText(_field, _question);
      await tester.pumpAndSettle();
      await _tapSend(tester);
      _expectQuoteDialog(wireText);
      expect(native.requests, isEmpty);
      await tester.tap(_cancelQuote);
      await tester.pumpAndSettle();
      expect(native.requests, isEmpty);
      expect(native.commits, isEmpty);
      expect(tester.widget<LunaChatFeed>(find.byType(LunaChatFeed))
          .messages.every((row) => row.replyToMessageId == null), isTrue);
      expect(_draft(tester), _question);
      expect(_quotePreview, findsOneWidget);

      await _tapSend(tester);
      _expectQuoteDialog(wireText);
      expect(native.requests, isEmpty);
      await tester.tap(_confirmQuote);
      await tester.pumpAndSettle();

      expect(native.requests, hasLength(1));
      final request = native.requests.single;
      expect(request.keys, unorderedEquals(['revision', 'id', 'messages', 'includeContext', 'consent']));
      expect(request['id'], isA<String>()); // Transport ID, not a quote source ID.
      expect(request['includeContext'], isTrue);
      expect(request['consent'], isTrue);
      final messages = (request['messages']! as List).cast<Map<Object?, Object?>>();
      expect(messages, hasLength(3));
      expect(messages.first.keys, unorderedEquals(['role', 'content']));
      expect(messages.first['role'], 'system');
      expect(messages.skip(1), [
        {'role': role, 'content': wireText},
        {'role': 'user', 'content': _question},
      ]);
      final envelope = jsonEncode(request);
      for (final id in [_sourceId, _otherId]) {
        expect(envelope, isNot(contains(id)));
      }
      for (final message in messages) {
        for (final excluded in [
          _otherUser, _otherAssistant, assistant ? _oldUser : _oldAssistant,
        ]) {
          expect(message['content'], isNot(contains(excluded)));
        }
      }

      expect(_quoteTitle, findsNothing);
      expect(_quotePreview, findsNothing);
      expect(_draft(tester), isEmpty);
      expect(find.text(_newReply), findsOneWidget);
      expect(native.requests, hasLength(1));
      expect(native.archive, beforeArchive,
          reason: 'the message may be displayed, but no commit did not alter the durable backup envelope');
      expect(mind.learned, [_sourceId, _otherId],
          reason: 'a one-shot quote cannot add evidence to Pocket mind');
      expect(pocket.savedTurnCount, 2, reason: 'quoted reply stays outside the local archive');
      expect(pocket.turns.map((turn) => turn.user), contains(_question));
      expect(pocket.turns.last.assistant, _newReply);
      final sentId = '${pocket.turns.last.id}:user';
      final sourceId = '$_sourceId:$role';
      final link = find.byKey(LunaChatFeed.replyLinkKey(sentId));
      expect(link.hitTestable(), findsOneWidget);
      final excerpt = find.descendant(of: link, matching: find.byType(LunaReplyExcerpt));
      expect(tester.widget<LunaReplyExcerpt>(excerpt).source?.id, sourceId);
      expect(tester.widget<LunaReplyExcerpt>(excerpt).source?.text, original);
      final sentBubble = find.byKey(LunaChatFeed.userBubbleKey(sentId));
      expect(find.descendant(of: sentBubble, matching: find.byType(LunaReplyExcerpt)), findsOneWidget);
      await tester.tap(link);
      // The highlight is transient; check it while the local jump is active.
      await tester.pump(const Duration(milliseconds: 300));
      final highlight = find.byKey(LunaChatFeed.replyHighlightKey(sourceId));
      expect(highlight, findsAtLeastNWidgets(1));
      expect(native.requests, hasLength(1), reason: 'local jump must not call the provider');
      expect(pocket.savedTurnCount, 2);
      expect(mind.learned, [_sourceId, _otherId]);
      expect(native.commits, isEmpty);
      expect(native.archive, beforeArchive);
      expect(native.version, beforeVersion);
      await _unmount(tester);

      final reopened = await open();
      expect(reopened.turns.map((turn) => turn.user), [_oldUser, _otherUser]);
      expect(reopened.turns.map((turn) => turn.assistant), [_oldAssistant, _otherAssistant]);
    });
  }

  testWidgets('Pocket local quote bubble has a stable key in the transient preview path', (tester) async {
    final mind = _ObservedMind();
    final pocket = await open(mind: mind);
    await _mount(tester, pocket);
    await _chooseQuote(tester, assistant: false);
    await tester.enterText(_field, _question);
    await _tapSend(tester);
    await tester.tap(_confirmQuote);
    await tester.pump(const Duration(milliseconds: 500));
    final sentId = '${pocket.turns.last.id}:user';
    expect(find.byKey(LunaChatFeed.userBubbleKey(sentId)), findsOneWidget);
    await _unmount(tester);
  });

  testWidgets('Pocket quote rechecks source after provider wait and preserves a new edit', (tester) async {
    final pocket = await open();
    await _mount(tester, pocket);
    await _chooseQuote(tester, assistant: false);
    await tester.enterText(_field, _question);
    native.pendingReply = Completer<String>();
    await _tapSend(tester);
    await tester.tap(_confirmQuote);
    await tester.pump(const Duration(milliseconds: 500));
    expect(native.requests, hasLength(0));
    await tester.pump(const Duration(milliseconds: 500));
    expect(native.requests, hasLength(1));
    expect(pocket.waitingForReply, isTrue);

    // The outgoing request owns the old quote, but a newer edit belongs to the
    // composer and must survive the old response acknowledgement.
    await tester.enterText(_field, _newReply);
    await pocket.withdraw(_sourceId);
    native.pendingReply!.complete(_newReply);
    native.pendingReply = null;
    await tester.pumpAndSettle();
    expect(find.byKey(LunaChatFeed.replyLinkKey('${pocket.turns.last.id}:user')), findsNothing);
    expect(_draft(tester), _newReply);
    expect(_quotePreview, findsOneWidget);
    expect(pocket.turns.any((turn) => turn.user == _question), isFalse);
    await _unmount(tester);
  });

  testWidgets('Pocket quote link uses the sent user message id and real feed anchors', (tester) async {
    final pocket = await open();
    await _mount(tester, pocket);
    await _chooseQuote(tester, assistant: false);
    await tester.enterText(_field, _question);
    await _tapSend(tester);
    await tester.tap(_confirmQuote);
    await tester.pumpAndSettle();
    final sentId = '${pocket.turns.last.id}:user';
    expect(find.byKey(LunaChatFeed.replyLinkKey(sentId)), findsOneWidget);
    expect(find.byKey(LunaChatFeed.replyLinkKey(pocket.turns.last.id)), findsNothing,
        reason: 'reply links are keyed by the actual user message id, not the turn id');
    expect(find.byKey(LunaChatFeed.userBubbleKey(sentId)), findsOneWidget);
    await _unmount(tester);
  });

  for (final reason in [
    'withdrawn', 'recall disabled', 'corrected', 'same id restored', 'expired', 'background', 'new topic', 'route left',
  ]) {
    testWidgets('Pocket sent partial quote: $reason hides link and blocks a stale tap', (tester) async {
      const feeling = '我今天有点累。';
      const correctable = '作品《晴塔》目标是保持轻快。';
      final original = switch (reason) {
        'expired' => feeling,
        'corrected' => correctable,
        'same id restored' => correctable,
        _ => _oldUser,
      };
      native = _NativePocket(now, sourceUser: original);
      messenger.setMockMethodCallHandler(_pocketChannel, native.handle);
      final mind = _ObservedMind();
      final pocket = await open(mind: mind);
      final sourceId = '$_sourceId:user';
      await _mount(tester, pocket, settingsPageBuilder: () => const Scaffold(
        body: Text('Local settings fixture'),
      ));
      // Use the actual feed's selection callback with an explicit UTF-16
      // range, independent of zoom-dependent drag-handle coordinates.
      final feed = find.byType(LunaChatFeed);
      tester.widget<LunaChatFeed>(feed).onReplySelection!(
        sourceId, const TextSelection(baseOffset: 2, extentOffset: 6),
      );
      final partial = original.substring(2, 6);
      await tester.pumpAndSettle();
      await tester.enterText(_field, _question);
      await tester.pumpAndSettle();
      await _tapSend(tester);
      _expectQuoteDialog('[引用·用户原话] $partial');
      await tester.tap(_confirmQuote);
      await tester.pumpAndSettle();
      final sentId = '${pocket.turns.last.id}:user';
      final link = find.byKey(LunaChatFeed.replyLinkKey(sentId));
      final excerpt = find.descendant(of: link, matching: find.byType(LunaReplyExcerpt));
      expect(tester.widget<LunaReplyExcerpt>(excerpt).source?.text, partial);
      final staleTap = tester.widget<GestureDetector>(link).onTap!;
      final sourceHighlight = find.byKey(LunaChatFeed.replyHighlightKey(sourceId));
      final request = native.requests.single;
      expect((request['messages']! as List)[1]['content'], '[引用·用户原话] $partial');
      expect(jsonEncode(request), isNot(contains(original)));
      expect(native.commits, isEmpty);
      expect(mind.learned, [_sourceId, _otherId],
          reason: 'a partial one-shot quote is not feedback or memory write');
      await tester.tap(link);
      await tester.pump(const Duration(milliseconds: 300));
      expect(sourceHighlight, findsAtLeastNWidgets(1));
      expect(native.requests, hasLength(1));

      switch (reason) {
        case 'withdrawn':
          await pocket.withdraw(_sourceId);
        case 'recall disabled':
          await pocket.setRecall(false);
          expect(pocket.recallEnabled, isFalse);
        case 'corrected':
          // Emulate the cognition path superseding the source without an
          // extra provider request, then let the controller notify the view.
          mind.onTurnCommitted(PocketTurn(
            id: 'correction', user: '更正《晴塔》的目标，改为保持凝重。',
            assistant: '已收到更正。', at: now.millisecondsSinceEpoch,
          ));
          expect(mind.isRecentSourceCurrent(_sourceId), isFalse);
          await pocket.stop();
        case 'same id restored':
          final old = pocket.turns.firstWhere((turn) => turn.id == _sourceId);
          native.liveRevision += '-restored';
          native.version++;
          native.archive = jsonEncode({
            'schema': 1,
            'epoch': 0,
            'mind': {'schema': 1, 'scope': 'perlica-private-mobile-v1', 'feedback': []},
            'turns': [
              {'id': _sourceId, 'user': correctable, 'assistant': _oldAssistant,
                'at': old.at, 'epoch': 0},
              {'id': _otherId, 'user': _otherUser, 'assistant': _otherAssistant,
                'at': now.subtract(const Duration(minutes: 1)).millisecondsSinceEpoch, 'epoch': 0},
            ],
          });
          await pocket.initialize();
          expect(pocket.turns.first.id, _sourceId);
          expect(identical(pocket.turns.first, old), isFalse);
        case 'expired':
          now = now.add(const Duration(hours: 24));
          await tester.pump(const Duration(hours: 24));
        case 'background':
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        case 'new topic':
          await pocket.newTopic();
        case 'route left':
          await tester.tap(find.byKey(PocketChat.settingsKey));
          await tester.pumpAndSettle();
          expect(find.text('Local settings fixture'), findsOneWidget);
      }
      staleTap(); // Run the pre-revocation closure before any rebuild.
      await tester.pump();
      expect(sourceHighlight, findsNothing);
      if (reason == 'background') {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      if (reason == 'recall disabled') await pocket.setRecall(true);
      if (reason == 'route left') {
        Navigator.of(tester.element(find.text('Local settings fixture'))).pop();
      }
      await tester.pumpAndSettle();
      expect(link, findsNothing);
      expect(sourceHighlight, findsNothing);
      expect(tester.widget<LunaChatFeed>(feed)
          .messages.every((row) => row.replyToMessageId == null), isTrue);
      expect(native.requests, hasLength(1));
      await _unmount(tester);
    });
  }

  for (final withdrawSource in [true, false]) {
    final change = withdrawSource ? 'withdrawn source' : 'rotated consent epoch';
    testWidgets('Pocket quote: $change while confirming never falls back to unquoted send', (tester) async {
      final pocket = await open();
      await _mount(tester, pocket);
      final quote = pocket.selectQuote('$_sourceId:user')!;
      final token = pocket.confirmationEpoch;
      expect(pocket.validQuote(quote), isTrue);
      await _chooseQuote(tester, assistant: false);
      await tester.enterText(_field, _question);
      await tester.pumpAndSettle();
      await _tapSend(tester);
      _expectQuoteDialog('[引用·用户原话] $_oldUser');

      // Simulate an authority change by the owner while this dialog is open.
      if (withdrawSource) {
        await pocket.withdraw(_sourceId);
        expect(pocket.selectQuote('$_sourceId:user'), isNull);
      } else {
        await pocket.stop();
        final freshlySelected = pocket.selectQuote('$_sourceId:user');
        expect(freshlySelected, isNotNull, reason: 'only the old permission changed');
        expect(pocket.validQuote(freshlySelected!), isTrue);
      }
      expect(pocket.confirmationEpoch, isNot(token));
      expect(pocket.validQuote(quote), isFalse);
      await tester.pumpAndSettle();
      final afterAuthorityChange = native.archive;
      final commitsAfterAuthorityChange = native.commits.length;
      await tester.tap(_confirmQuote);
      await tester.pumpAndSettle();

      expect(_quoteTitle, findsNothing);
      expect(_draft(tester), _question);
      expect(_quotePreview, findsOneWidget);
      expect(native.requests, isEmpty);
      expect(find.text('草稿或权限已变化，请重新确认'), findsOneWidget);
      // Retrying the same stale draft also cannot become a normal send.
      await _tapSend(tester);
      expect(_confirmQuote, findsNothing);
      expect(find.text('引用已失效，请移除或重新引用；未发送'), findsOneWidget);
      expect(native.requests, isEmpty);
      expect(native.archive, afterAuthorityChange);
      expect(native.commits, hasLength(commitsAfterAuthorityChange));
      expect(pocket.turns.any((turn) => turn.user == _question), isFalse);
      await _unmount(tester);
    });
  }

  testWidgets('Pocket with recall off: archived text remains readable but no quote action is offered', (tester) async {
    native.recall = false;
    final pocket = await open();
    await _mount(tester, pocket);
    expect(pocket.selectQuote('$_sourceId:user'), isNull);
    await _longPress(tester, assistant: false);
    expect(find.byKey(LunaChatFeed.copyCapsuleKey), findsOneWidget);
    expect(_quoteAction, findsNothing);
    expect(_readAction, findsNothing);
    expect(_quotePreview, findsNothing);
    expect(native.requests, isEmpty);
    await _unmount(tester);
  });

  test('Pocket quote controller rejects a substitute quote and a stale consent token', () async {
    final pocket = await open();
    final quote = pocket.selectQuote('$_sourceId:user')!;
    final substitute = pocket.selectQuote('$_sourceId:user')!;
    final oldToken = pocket.confirmationEpoch;
    expect(pocket.admissionFor(_question), PocketAdmission.ordinary);
    expect(substitute.previewText, quote.previewText);
    expect(pocket.validQuote(substitute), isTrue);
    expect(await pocket.send(
      _question,
      once: true,
      confirmExternal: true,
      externalEpoch: oldToken,
      confirmedText: _question,
      quote: quote,
      confirmedQuote: substitute,
    ), isFalse, reason: 'rendering the same text does not copy consent');

    await pocket.stop();
    final fresh = pocket.selectQuote('$_sourceId:user')!;
    expect(pocket.validQuote(fresh), isTrue);
    expect(await pocket.send(
      _question,
      once: true,
      confirmExternal: true,
      externalEpoch: oldToken,
      confirmedText: _question,
      quote: fresh,
      confirmedQuote: fresh,
    ), isFalse, reason: 'refreshing the source does not refresh consent');
    expect(native.requests, isEmpty);
    expect(native.commits, isEmpty);
    expect(pocket.turns, hasLength(2));
  });

  test('Pocket quote controller refuses to attach context to an isolated question', () async {
    final pocket = await open();
    final quote = pocket.selectQuote('$_sourceId:user')!;
    expect(pocket.admissionFor(_isolatedQuestion), PocketAdmission.isolated);
    expect(pocket.validQuote(quote), isTrue);
    expect(await pocket.send(
      _isolatedQuestion,
      once: true,
      confirmExternal: true,
      externalEpoch: pocket.confirmationEpoch,
      confirmedText: _isolatedQuestion,
      quote: quote,
      confirmedQuote: quote,
    ), isFalse);
    expect(native.requests, isEmpty);
    expect(native.commits, isEmpty);
    expect(pocket.turns, hasLength(2));
  });

  testWidgets('Pocket assistant long press: only explicit consent sends exact reply to global TTS', (tester) async {
    final api = _SyntheticVoiceApi();
    final restoreRust = LunaRustBridge.useMockMemoryApi(api);
    final originalConfig = LunaVoice.config.value;
    final originalPlaying = LunaVoice.playing.value;
    final originalCall = LunaVoice.activeCall;
    LunaVoice.config.value = _voiceConfig;
    LunaVoice.playing.value = null;
    LunaVoice.activeCall = null;
    final playback = <List<int>>[];
    messenger.setMockMethodCallHandler(_voiceChannel, (call) async {
      expect(call.method, 'play');
      final args = call.arguments as Map<Object?, Object?>;
      expect(args['speed'], 1.0);
      expect(LunaVoice.playing.value?.id, startsWith(PocketReadAloudController.playbackPrefix));
      playback.add(List<int>.of(args['wav']! as Uint8List));
      return true;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(_voiceChannel, null);
      LunaVoice.config.value = originalConfig;
      LunaVoice.playing.value = originalPlaying;
      LunaVoice.activeCall = originalCall;
      restoreRust();
    });

    final pocket = await open();
    final beforeArchive = native.archive;
    await _mount(tester, pocket);
    expect(api.requests, isEmpty, reason: 'opening chat must not read archived replies aloud');
    expect(playback, isEmpty);

    Future<void> showReadPreview() async {
      await _longPress(tester, assistant: true);
      expect(_readAction.hitTestable(), findsOneWidget);
      expect(api.requests, isEmpty);
      await tester.tap(_readAction);
      await tester.pumpAndSettle();
      expect(find.text('朗读这一条小佩回复？'), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(PocketReadAloudController.textKey)).data, _oldAssistant);
      expect(find.text('语音合成服务：https://pocket-speech.invalid/v1/audio/speech'), findsOneWidget);
      expect(find.text('合成模型：fixture-tts'), findsOneWidget);
      expect(find.textContaining(_voiceConfig.key), findsNothing);
      expect(api.requests, isEmpty);
      expect(playback, isEmpty);
    }

    await showReadPreview();
    await tester.tap(find.byKey(PocketReadAloudController.cancelKey));
    await tester.pumpAndSettle();
    expect(api.requests, isEmpty);
    expect(playback, isEmpty);

    await showReadPreview();
    await tester.tap(find.byKey(PocketReadAloudController.confirmKey));
    await tester.pumpAndSettle();
    expect(api.requests, [(
      base: _voiceConfig.base,
      model: _voiceConfig.tts,
      voice: 'fixture-pocket-timbre',
      speed: 1.0,
      text: _oldAssistant,
    )]);
    expect(playback, isEmpty, reason: 'there is no audio until synthesis returns');
    expect(LunaVoice.playing.value, isNull);

    // Playback is mocked at the device channel, so these bytes are just a
    // canary proving that only the confirmed synthesis result reaches it.
    api.audio.complete(Uint8List.fromList([1, 7, 2, 9]));
    await tester.pumpAndSettle();
    expect(playback, [[1, 7, 2, 9]]);
    expect(api.requests, hasLength(1));
    expect(LunaVoice.playing.value, isNull);
    expect(native.requests, isEmpty);
    expect(native.commits, isEmpty);
    expect(native.archive, beforeArchive);
    await _unmount(tester);
  });
}
