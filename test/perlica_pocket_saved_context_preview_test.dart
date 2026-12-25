import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(PerlicaPocketBridge.channelName);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var configured = false;
  var history = false;
  var recall = false;
  var revision = 0;
  var version = 0;
  var archive = '';
  var failChat = false;
  final chats = <Map<Object?, Object?>>[];

  Map<String, Object?> state() => {
    'configured': configured,
    'provider': configured ? 'synthetic' : '',
    'endpoint': configured ? 'https://example.invalid/v1/chat/completions' : '',
    'model': configured ? 'synthetic-model' : '',
    'revision': 'r$revision',
    'history': history,
    'recall': recall,
    'initiative': false,
  };

  setUp(() {
    configured = history = recall = false;
    revision = version = 0;
    archive = '';
    failChat = false;
    chats.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map<Object?, Object?>? ?? {};
      switch (call.method) {
        case 'status': return state();
        case 'configure':
          configured = true;
          revision++;
          return state();
        case 'preferences':
          history = args['history'] as bool;
          recall = args['recall'] as bool;
          revision++;
          return state();
        case 'load': return {'version': version, 'data': archive};
        case 'commit':
          archive = args['data'] as String;
          return {'version': ++version};
        case 'chat':
          chats.add(args);
          if (failChat) throw PlatformException(code: 'synthetic_failure');
          return {'id': args['id'], 'text': '合成回复'};
        case 'cancel': return {'cancelled': true};
        default: throw MissingPluginException();
      }
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<PerlicaPocketController> open() async {
    final c = PerlicaPocketController();
    addTearDown(c.dispose);
    await c.initialize();
    await c.configure(provider: 'synthetic', endpoint: 'https://example.invalid/v1/chat/completions',
      model: 'synthetic-model', apiKey: 'synthetic-only', consent: true);
    await c.setHistory(true);
    await c.setRecall(true);
    return c;
  }

  Future<bool> send(PerlicaPocketController c, String q, {PocketSavedContextPreview? preview, bool include = false}) =>
      c.send(q, confirmExternal: true, externalEpoch: c.confirmationEpoch,
        confirmedText: q, includeContext: include, confirmedSavedContext: preview);

  test('discloses exact role/text rows and sends only those rows when confirmed', () async {
    final c = await open();
    const source = '作品《月港》目标是保持人物语气克制。';
    expect(await send(c, source), isTrue);
    const q = '《月港》的目标怎么调整？';
    final p = c.savedContextPreview(q)!;
    expect(p.rows, isNotEmpty);
    expect(p.rows.every((row) => row.length == 2 && row.keys.toSet().containsAll({'role', 'text'})), isTrue);
    expect(p.rows.map((row) => row['text']).join(), contains('保持人物语气克制'));
    expect(p.rows.map((row) => row['text']).join(), isNot(contains(q)));
    expect(p.rows.map((row) => row['role']), everyElement('user'));
    expect(p.contextBytes, utf8.encode(jsonEncode(p.rows)).length);
    expect(() => p.rows.clear(), throwsUnsupportedError);
    expect(() => p.rows.first['text'] = '未确认的改动', throwsUnsupportedError);
    expect(await send(c, q, preview: p, include: true), isTrue);
    final messages = (chats.last['messages'] as List).cast<Map>();
    final sentRows = messages.skip(1).take(messages.length - 2).toList();
    expect(sentRows.length, p.rows.length);
    for (var i = 0; i < p.rows.length; i++) {
      expect(sentRows[i]['role'], p.rows[i]['role']);
      expect(sentRows[i]['content'], p.rows[i]['text']);
    }
  });

  test('an explicit model draft edit discloses its actual assistant role and label', () async {
    final c = await open();
    expect(await send(c, '帮我写一段月港故事。'), isTrue);
    const q = '刚才那版再改得短一点。';
    final p = c.savedContextPreview(q)!;
    final draft = p.rows.singleWhere((row) => row['role'] == 'assistant');
    expect(draft['text'], contains('模型草案'));
    expect(draft['text'], contains('合成回复'));
    expect(await send(c, q, preview: p, include: true), isTrue);
    final messages = (chats.last['messages'] as List).cast<Map>();
    expect(messages.skip(1).take(messages.length - 2).map((row) =>
      {'role': row['role'], 'text': row['content']}).toList(), p.rows);
  });

  test('stale, substituted, changed-question, refused, and once-bound previews fail closed', () async {
    final c = await open();
    expect(await send(c, '作品《月港》目标是保持人物语气克制。'), isTrue);
    const q = '《月港》目标是什么？';
    final p = c.savedContextPreview(q)!;
    expect(await send(c, '另一问题？', preview: p, include: true), isFalse);
    // A preview from another controller cannot substitute for this exact object.
    final other = await open();
    final forged = other.savedContextPreview(q)!;
    expect(await send(c, q, preview: forged, include: true), isFalse);
    expect(await c.send('不要记住或引用旧内容', confirmExternal: true,
      externalEpoch: c.confirmationEpoch, confirmedText: '不要记住或引用旧内容',
      includeContext: true, confirmedSavedContext: p), isFalse);
    expect(await c.send(q, once: true, confirmExternal: true,
      externalEpoch: c.confirmationEpoch, confirmedText: q, includeContext: true,
      confirmedSavedContext: p), isFalse);
    expect(chats, hasLength(1));
  });

  test('controller identity and archive mutation invalidate preview', () async {
    final c = await open();
    expect(await send(c, '作品《月港》目标是保持人物语气克制。'), isTrue);
    const q = '《月港》目标是什么？';
    final p = c.savedContextPreview(q)!;
    final other = await open();
    expect(await send(other, q, preview: p, include: true), isFalse);
    await c.withdraw(c.turns.first.id);
    expect(await send(c, q, preview: p, include: true), isFalse);
    expect(chats, hasLength(1));
  });

  test('a preview cannot be replayed with a fresh external epoch after stop or background', () async {
    final c = await open();
    expect(await send(c, '作品《月港》目标是保持人物语气克制。'), isTrue);
    const q = '《月港》目标是什么？';
    final original = c.savedContextPreview(q)!;
    expect(original.confirmationEpoch, c.confirmationEpoch);
    await c.stop();
    expect(c.confirmationEpoch, isNot(original.confirmationEpoch));
    expect(await send(c, q, preview: original, include: true), isFalse);
    final afterStop = c.savedContextPreview(q)!;
    expect(afterStop.rows, original.rows);
    await c.background();
    await c.resume();
    expect(c.ready, isTrue);
    expect(c.confirmationEpoch, isNot(afterStop.confirmationEpoch));
    expect(await send(c, q, preview: afterStop, include: true), isFalse);
    expect(chats, hasLength(1));
    expect(await send(c, q, preview: c.savedContextPreview(q), include: true), isTrue);
  });

  test('saved-context approval cannot replay its per-request confirmation epoch', () async {
    final c = await open();
    expect(await send(c, '作品《月港》目标是保持人物语气克制。'), isTrue);
    const q = '《月港》目标是什么？';
    final epoch = c.confirmationEpoch;
    final preview = c.savedContextPreview(q)!;
    expect(await c.send(q, confirmExternal: true, externalEpoch: epoch,
        confirmedText: q, includeContext: true, confirmedSavedContext: preview), isTrue);
    // The successful request consumed this exact confirmation epoch. Reusing
    // both the old disclosure and old token must not issue another request.
    expect(await c.send(q, confirmExternal: true, externalEpoch: epoch,
        confirmedText: q, includeContext: true, confirmedSavedContext: preview), isFalse);
    expect(chats, hasLength(2));
  });

  test('even a failed ordinary send consumes the old saved preview without changing archive', () async {
    final c = await open();
    expect(await send(c, '作品《月港》目标是保持人物语气克制。'), isTrue);
    const q = '《月港》目标是什么？';
    final original = c.savedContextPreview(q)!;
    failChat = true;
    expect(await send(c, '今天聊聊天气。'), isFalse);
    failChat = false;
    expect(version, original.archiveVersion);
    expect(c.confirmationEpoch, isNot(original.confirmationEpoch));
    expect(await send(c, q, preview: original, include: true), isFalse);
    expect(chats, hasLength(2));
  });

  test('reconfiguring the same settings invalidates old preview despite fresh confirmation', () async {
    final c = await open();
    expect(await send(c, '作品《月港》目标是保持人物语气克制。'), isTrue);
    const q = '《月港》目标是什么？';
    final p = c.savedContextPreview(q)!;
    await c.configure(provider: 'synthetic', endpoint: 'https://example.invalid/v1/chat/completions',
      model: 'synthetic-model', apiKey: 'synthetic-only', consent: true);
    expect(c.ready, isTrue);
    expect(c.confirmationEpoch, isNot(p.confirmationEpoch));
    expect(await send(c, q, preview: p, include: true), isFalse);
    expect(chats, hasLength(1));
  });

  test('discard is identity-only and a replacement dialog remains usable', () async {
    final c = await open();
    expect(await send(c, '作品《月港》目标是保持人物语气克制。'), isTrue);
    const q = '《月港》目标是什么？';
    final original = c.savedContextPreview(q)!;
    c.discardSavedContextPreview(original);
    expect(await send(c, q, preview: original, include: true), isFalse);
    final replacement = c.savedContextPreview(q)!;
    c.discardSavedContextPreview(original);
    expect(await send(c, q, preview: replacement, include: true), isTrue);
    expect(chats, hasLength(2));
  });

  test('reentrant withdrawal of a saved source aborts send before chat', () async {
    final c = await open();
    expect(await send(c, '作品《月港》目标是保持人物语气克制。'), isTrue);
    const q = '《月港》目标是什么？';
    final p = c.savedContextPreview(q)!;
    final sourceId = c.turns.single.id;
    Future<void>? withdrawal;
    c.addListener(() {
      if (c.waitingForReply && withdrawal == null) withdrawal = c.withdraw(sourceId);
    });
    expect(await send(c, q, preview: p, include: true), isFalse);
    expect(withdrawal, isNotNull);
    await withdrawal!;
    expect(chats, hasLength(1));
  });

  test('reentrant transient withdrawal rotates consent even without generation change', () async {
    final c = await open();
    expect(await send(c, '作品《月港》目标是保持人物语气克制。'), isTrue);
    const q = '《月港》目标是什么？';
    const local = '临时问题。';
    expect(await c.send(local, once: true, confirmExternal: true,
      externalEpoch: c.confirmationEpoch, confirmedText: local), isTrue);
    final transientId = c.turns.singleWhere((turn) => turn.user == local).id;
    // A completed fresh ordinary turn ends the one-shot barrier.
    expect(await send(c, '天气不错。'), isTrue);
    final p = c.savedContextPreview(q)!;
    var revoked = false;
    c.addListener(() {
      if (c.waitingForReply && !revoked) {
        revoked = true;
        c.withdraw(transientId);
      }
    });
    expect(await send(c, q, preview: p, include: true), isFalse);
    expect(revoked, isTrue);
    expect(chats, hasLength(3));
    expect(c.needsConfirmation, isTrue);
  });

  test('ordinary text broadcast of pending state cannot outlive a reentrant revocation', () async {
    final c = await open();
    const temporary = '撤回用的本机临时问句。';
    expect(await c.send(temporary, once: true, confirmExternal: true,
      externalEpoch: c.confirmationEpoch, confirmedText: temporary), isTrue);
    final id = c.turns.single.id;
    var revoked = false;
    c.addListener(() {
      if (c.waitingForReply && !revoked) {
        revoked = true;
        c.withdraw(id);
      }
    });
    expect(await send(c, '本次普通文字。'), isFalse);
    expect(revoked, isTrue);
    expect(chats, hasLength(1));
    expect(c.needsConfirmation, isTrue);
  });
}
