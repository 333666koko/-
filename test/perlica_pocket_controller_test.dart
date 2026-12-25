import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(PerlicaPocketBridge.channelName);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  const project = '我在做《月港》作品，目标是保持人物语气克制。';
  const question = '月港的目标怎么调整？';
  late bool configured, history, recall, initiative, failCommit;
  late int revision, version;
  late String archive;
  late DateTime now;
  Completer<void>? chatStarted;
  Completer<String>? pendingChat;
  Completer<void>? pendingCommit;
  Completer<void>? commitStarted;

  Map<String, Object?> state() => <String, Object?>{
    'configured': configured,
    'provider': configured ? 'test-provider' : '',
    'endpoint': configured ? 'https://example.invalid/v1/chat/completions' : '',
    'model': configured ? 'test-model' : '',
    'revision': 'r$revision',
    'history': history,
    'recall': recall,
    'initiative': initiative,
  };

  setUp(() {
    configured = history = recall = initiative = failCommit = false;
    revision = version = 0;
    archive = '';
    final local = DateTime.now();
    now = DateTime(local.year, local.month, local.day - 1, 12);
    calls.clear();
    chatStarted = null;
    pendingChat = null;
    pendingCommit = null;
    commitStarted = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      final args = call.arguments as Map<Object?, Object?>? ?? const <Object?, Object?>{};
      if (call.method != 'status') expect(args['revision'], 'r$revision');
      switch (call.method) {
        case 'status':
          return state();
        case 'configure':
          expect(args['consent'], isTrue);
          configured = true;
          recall = initiative = false;
          revision++;
          return state();
        case 'disconnect':
          configured = recall = initiative = false;
          revision++;
          return state();
        case 'preferences':
          history = args['history'] as bool;
          recall = args['recall'] as bool;
          initiative = args['initiative'] as bool;
          revision++;
          return state();
        case 'clearHistory':
          archive = '';
          version++;
          revision++;
          return <String, Object?>{...state(), 'version': version};
        case 'load':
          expect(history, isTrue);
          return <String, Object?>{'version': version, 'data': archive};
        case 'commit':
          expect(history, isTrue);
          expect(args['version'], version);
          if (failCommit) throw PlatformException(code: 'POCKET_STORAGE_FAILED');
          final blockedCommit = pendingCommit;
          if (blockedCommit != null) {
            pendingCommit = null;
            commitStarted?.complete();
            await blockedCommit.future;
            // Native CAS is single-commit: a racing UI stop has not revoked the
            // history lease, and stale reply is removed by exact next CAS.
          }
          archive = args['data']! as String;
          return <String, Object?>{'version': ++version};
        case 'chat':
          expect(args['consent'], isTrue);
          final messages = args['messages']! as List<Object?>;
          if (!history || !recall) expect(messages, hasLength(2));
          chatStarted?.complete();
          final response = pendingChat == null ? '合成模型回复。' : await pendingChat!.future;
          return <String, Object?>{'id': args['id'], 'text': response};
        case 'cancel':
          return <String, Object?>{'cancelled': true};
        default:
          throw MissingPluginException();
      }
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<void> configure(PerlicaPocketController controller) => controller.configure(
    provider: 'test-provider', endpoint: 'https://example.invalid/v1/chat/completions',
    model: 'test-model', apiKey: 'not-a-real-key', consent: true,
  );

  Future<PerlicaPocketController> open({bool configureFirst = false}) async {
    final controller = PerlicaPocketController(now: () => now);
    addTearDown(controller.dispose);
    await controller.initialize();
    if (configureFirst) await configure(controller);
    return controller;
  }

  Future<bool> sendConfirmed(PerlicaPocketController controller, String text, {bool context = false, bool once = false}) =>
      controller.send(text, confirmExternal: true, externalEpoch: controller.confirmationEpoch,
          confirmedText: text, includeContext: context, once: once,
          confirmedSavedContext: context ? controller.savedContextPreview(text) : null);

  Iterable<MethodCall> named(String method) => calls.where((call) => call.method == method);
  List<Map<Object?, Object?>> lastMessages() =>
      ((named('chat').last.arguments as Map<Object?, Object?>)['messages']! as List<Object?>)
          .cast<Map<Object?, Object?>>();

  test('offline bootstrap; first send requires a fresh confirmation epoch', () async {
    final controller = await open();
    expect(calls.map((c) => c.method), ['status']);
    expect(controller.confirmationEpoch, isNull);
    expect(await controller.send('未配置'), isFalse);
    await configure(controller);
    final first = controller.confirmationEpoch;
    expect(first, isNotNull);
    expect(controller.needsConfirmation, isTrue);
    expect(await controller.send('不外发'), isFalse);
    expect(await controller.send('没有确认代次', confirmExternal: true), isFalse);
    expect(named('chat'), isEmpty);
    await controller.initialize();
    expect(controller.needsConfirmation, isTrue);
    expect(controller.confirmationEpoch, isNot(first));
    expect(await controller.send('旧确认', confirmExternal: true, externalEpoch: first), isFalse);
    expect(await sendConfirmed(controller, '  你好  '), isTrue);
    expect(named('chat'), hasLength(1));
    expect(lastMessages().first['content'], contains('佩丽卡'));
    expect(lastMessages().last['content'], '  你好  ');
    expect(controller.needsConfirmation, isFalse);
    expect(controller.turns.single.assistant, '合成模型回复。');
  });

  test('successful text send does not replay its stale external epoch', () async {
    final controller = await open(configureFirst: true);
    final firstEpoch = controller.confirmationEpoch;
    expect(await controller.send('第一条已确认文本', confirmExternal: true,
        externalEpoch: firstEpoch, confirmedText: '第一条已确认文本'), isTrue);
    expect(await controller.send('第二条复用旧确认', confirmExternal: true,
        externalEpoch: firstEpoch, confirmedText: '第二条复用旧确认'), isFalse);
    expect(named('chat'), hasLength(1));
  });

  test('config, preference and background changes invalidate a held dialog', () async {
    final controller = await open(configureFirst: true);
    final original = controller.confirmationEpoch;
    await controller.setHistory(true);
    expect(await controller.send('旧设置确认', confirmExternal: true, externalEpoch: original), isFalse);
    final priorConfig = controller.confirmationEpoch;
    await configure(controller);
    expect(await controller.send('旧配置确认', confirmExternal: true, externalEpoch: priorConfig), isFalse);
    final foreground = controller.confirmationEpoch;
    await controller.background();
    expect(controller.confirmationEpoch, isNull);
    await controller.resume();
    expect(await controller.send('旧前台确认', confirmExternal: true, externalEpoch: foreground), isFalse);
    expect(named('chat'), isEmpty);
    expect(await sendConfirmed(controller, '新范围确认'), isTrue);
  });

  test('failed text bridge requires fresh confirmation and leaves no failed turn', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    expect(await sendConfirmed(controller, '建立一个成功回合'), isTrue);
    expect(controller.needsConfirmation, isFalse);
    final saved = archive;
    var uncertainSignals = 0;
    pendingChat = Completer<String>();
    chatStarted = Completer<void>();
    final failed = controller.send('一条合成失败请求',
      onUnconfirmedTextRequest: () => uncertainSignals++,
    );
    await chatStarted!.future;
    pendingChat!.completeError(PlatformException(code: 'SYNTHETIC_REPLY_UNKNOWN'));
    expect(await failed, isFalse);
    expect(uncertainSignals, 1);
    expect(controller.needsConfirmation, isTrue);
    expect(controller.turns, hasLength(1));
    expect(archive, saved);
    expect(await controller.send('一条合成失败请求'), isFalse);
    expect(named('chat'), hasLength(2));
    pendingChat = null;
    chatStarted = null;
    expect(await sendConfirmed(controller, '一条合成失败请求'), isTrue);
    expect(named('chat'), hasLength(3));
    expect(controller.turns, hasLength(2));
  });

  test('archive failure after a model reply does not offer a transport retry', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    failCommit = true;
    var uncertainSignals = 0;
    const text = '网络成功但合成档案写入失败';
    expect(await controller.send(text, confirmExternal: true,
      externalEpoch: controller.confirmationEpoch, confirmedText: text,
      onUnconfirmedTextRequest: () => uncertainSignals++,
    ), isFalse);
    expect(named('chat'), hasLength(1));
    expect(named('commit'), hasLength(1));
    expect(uncertainSignals, 0);
    expect(controller.turns, isEmpty);
  });

  test('archive health reports exact UTF-8 serialized byte count for readable archive', () async {
    final controller = await open(configureFirst: true);
    expect(controller.archiveBytes, 0);
    expect(controller.archiveLimitBytes, 2 * 1024 * 1024);
    expect(controller.archiveNearLimit, isFalse);
    await controller.setHistory(true);
    final readableBase = controller.archiveBytes;
    expect(readableBase, greaterThan(0)); // includes versioned local mind/agenda envelope
    expect(controller.archiveNearLimit, isFalse);
    expect(await sendConfirmed(controller, '容量测量🙂'), isTrue);
    expect(controller.archiveBytes, utf8.encode(archive).length);
    expect(controller.archiveBytes, greaterThan(readableBase));
  });

  test('archive near-limit gate uses exact UTF-8 byte threshold, not characters', () {
    final ascii = List<String>.filled(2048, 'a').join();
    final emoji = List<String>.filled(128, '🙂').join();
    expect(PerlicaPocketController.serializedUtf8Bytes(ascii), 2048);
    expect(PerlicaPocketController.serializedUtf8Bytes(emoji), 512);
    final limit = 2 * 1024 * 1024;
    final threshold = (limit * .85).floor();
    expect(PerlicaPocketController.archiveBytesNearLimit(threshold - 1, limit), isFalse);
    expect(PerlicaPocketController.archiveBytesNearLimit(threshold, limit), isTrue);
    expect(PerlicaPocketController.archiveBytesNearLimit(limit, limit), isTrue);
  });

  test('write preview is advisory, exact UTF-8, and never commits', () async {
    final controller = await open(configureFirst: true);
    expect(controller.previewArchiveWriteBytes(user: '测量🙂', assistant: '回复'), isNull);
    await controller.setHistory(true);
    final beforeBytes = controller.archiveBytes;
    final beforeCommits = named('commit').length;
    final preview = controller.previewArchiveWriteBytes(user: '测量🙂', assistant: '合成回复');
    expect(preview, greaterThan(beforeBytes));
    expect(controller.archiveBytes, beforeBytes);
    expect(named('commit'), hasLength(beforeCommits));
    expect(controller.turns, isEmpty);
  });

  test('archive-turn preview is exact to a large next turn and remains read-only', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    final before = controller.archiveBytes;
    final requests = named('chat').length;
    final draft = List<String>.filled(1_000_000, '界').join();
    final predicted = controller.previewArchiveTurnBytes(user: draft, assistant: '…');
    expect(predicted, greaterThan(before));
    expect(controller.archiveBytes, before);
    expect(named('chat').length, requests);
    expect(named('commit'), isEmpty);
    expect(controller.turns, isEmpty);
  });

  test('archive-turn preflight estimates above-cap candidate before any chat', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    final enormous = List<String>.filled(2 * 1024 * 1024 + 32, 'x').join();
    final preview = controller.previewArchiveTurnBytes(user: enormous, assistant: '回复');
    expect(preview, greaterThan(controller.archiveLimitBytes));
    expect(named('chat'), isEmpty);
    expect(named('commit'), isEmpty);
    expect(controller.turns, isEmpty);
  });

  test('a real text turn larger than the cap is temporary and leaves prior archive intact', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    expect(await sendConfirmed(controller, '保留的小档案回合'), isTrue);
    final oldArchive = archive;
    final oldCount = controller.savedTurnCount;
    final oversized = List<String>.filled(2 * 1024 * 1024 + 64, 'x').join();
    expect(controller.previewArchiveTurnBytes(user: oversized, assistant: '合成回复'),
        greaterThan(controller.archiveLimitBytes));
    expect(await sendConfirmed(controller, oversized), isTrue,
        reason: 'Model request is allowed only after normal one-shot confirmation; local overflow is not a failed provider reply.');
    expect(named('chat'), hasLength(2));
    expect(named('commit'), hasLength(oldCount));
    expect(archive, oldArchive);
    expect(controller.savedTurnCount, oldCount);
    expect(controller.turns.length, oldCount + 1);
    expect(controller.status, contains('暂时显示'));
    expect(controller.archiveBytes, utf8.encode(oldArchive).length);
  });

  test('saved context is opt-in for each send and once has no future footprint', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    await controller.setRecall(true);
    expect(await sendConfirmed(controller, project), isTrue);
    expect(await controller.send(question), isTrue);
    expect(lastMessages(), hasLength(2));
    expect(await controller.send(question, includeContext: true), isFalse);
    expect(await sendConfirmed(controller, question, context: true), isTrue);
    expect(lastMessages().length, greaterThan(2));

    expect(await sendConfirmed(controller, '一次性文本独有标记', once: true), isTrue);
    expect(lastMessages(), hasLength(2));
    expect(archive, isNot(contains('一次性文本独有标记')));
    expect(await sendConfirmed(controller, '刚才那版再改一下', context: true), isFalse);
    expect(await sendConfirmed(controller, '刚才那版再改一下'), isTrue);
    expect(lastMessages(), hasLength(2));
    expect(controller.turns.any((turn) => turn.user == '一次性文本独有标记'), isTrue);
    final reopened = await open();
    expect(reopened.turns.any((turn) => turn.user == '一次性文本独有标记'), isFalse);
  });

  test('exact refusal cannot be overruled, isolated text needs a fresh one-shot grant', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    await controller.setRecall(true);
    expect(await sendConfirmed(controller, project), isTrue);
    final before = archive;
    const refusal = '请不要将这段对话保存下来。';
    expect(controller.admissionFor(refusal), PocketAdmission.blocked);
    expect(await sendConfirmed(controller, refusal, once: true, context: true), isFalse);
    expect(named('chat'), hasLength(1));
    expect(archive, before);
    const isolated = '仅本次：作品标题怎么写？';
    expect(controller.admissionFor(isolated), PocketAdmission.isolated);
    expect(await sendConfirmed(controller, isolated, context: true), isFalse);
    expect(await controller.send(isolated, once: true), isFalse);
    expect(await controller.send(isolated, once: true, confirmExternal: true,
        externalEpoch: controller.confirmationEpoch, confirmedText: '不同的文本'), isFalse);
    expect(named('chat'), hasLength(1));
    expect(await sendConfirmed(controller, isolated, once: true, context: true), isFalse);
    expect(await sendConfirmed(controller, isolated, once: true), isTrue);
    expect(lastMessages(), hasLength(2));
    expect(lastMessages().last['content'], isolated);
    expect(archive, before);
    expect(await sendConfirmed(controller, '刚才那版再改一下。', context: true), isFalse);
    expect(await sendConfirmed(controller, '刚才那版再改一下。'), isTrue);
    expect(lastMessages(), hasLength(2));
  });

  test('even an explicit foreground remember request cannot skip exact per-send review', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    await controller.setRecall(true);
    expect(await sendConfirmed(controller, project), isTrue);
    expect(controller.contextApproved, isFalse);
    final token = controller.confirmationEpoch;
    Future<bool> confirmed() => controller.send(question, includeContext: true, confirmExternal: true,
        externalEpoch: controller.confirmationEpoch, confirmedText: question,
        confirmedSavedContext: controller.savedContextPreview(question), rememberExternal: true);
    expect(await confirmed(), isTrue);
    expect(controller.contextApproved, isTrue);
    expect(controller.confirmationEpoch, isNot(token));
    expect(lastMessages().length, greaterThan(2));
    final count = named('chat').length;
    expect(await controller.send(question, includeContext: true), isFalse);
    expect(named('chat'), hasLength(count));
    expect(await confirmed(), isTrue);
    expect(lastMessages().length, greaterThan(2));
    expect(await controller.send(question), isTrue);
    expect(lastMessages(), hasLength(2));
    expect(controller.contextApproved, isTrue);
    await controller.stop();
    expect(controller.contextApproved, isFalse);
    expect(await controller.send(question, includeContext: true), isFalse);
    expect(await sendConfirmed(controller, question), isTrue);
    expect(controller.contextApproved, isFalse);
    expect(await controller.send(question, includeContext: true), isFalse);

    expect(await confirmed(), isTrue);
    await controller.background();
    await controller.resume();
    expect(controller.contextApproved, isFalse);
    expect(await controller.send(question, includeContext: true), isFalse);
    expect(await confirmed(), isTrue);
    await controller.newTopic();
    expect(controller.contextApproved, isFalse);
  });

  test('feedback survives reopen with provenance and disappears after durable withdrawal', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    await controller.setRecall(true);
    expect(await sendConfirmed(controller, project), isTrue);
    final source = controller.turns.single;
    controller.feedback(source.id, 'not_helpful');
    await controller.pendingWrites;
    expect(controller.status, '反馈已保存');
    expect(archive, contains('feedback:${source.id}'));
    controller.dispose();

    final reopened = await open();
    expect(reopened.turns.single.id, source.id);
    expect(reopened.evidence.where((row) => row.kind == PocketEvidenceKind.feedback).single.sourceTurnId, source.id);
    expect(await sendConfirmed(reopened, question, context: true), isTrue);
    expect(lastMessages().any((message) => (message['content']! as String).contains('本人反馈')), isTrue);
    expect(lastMessages().any((message) => (message['content']! as String).contains(source.id)), isFalse);
    await reopened.withdraw(source.id);
    expect(reopened.status, '本机条目已撤回');
    expect(archive, isNot(contains(source.id)));
    reopened.dispose();

    final afterWithdrawal = await open();
    expect(afterWithdrawal.evidence.where((row) => row.kind == PocketEvidenceKind.feedback), isEmpty);
    expect(afterWithdrawal.turns.any((turn) => turn.id == source.id), isFalse);
    expect(await sendConfirmed(afterWithdrawal, question, context: true), isFalse);
    expect(await sendConfirmed(afterWithdrawal, question), isTrue);
    expect(lastMessages().any((message) => (message['content']! as String).contains('人物语气克制')), isFalse);
  });

  test('history pause clears memory; normal sends do not read paused history', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    await controller.setRecall(true);
    expect(await sendConfirmed(controller, project), isTrue);
    final saved = archive;
    await controller.setHistory(false);
    expect(controller.turns, isEmpty);
    expect(controller.evidence, isEmpty);
    expect(controller.recallEnabled, isFalse);
    final numberOfLoads = named('load').length;
    expect(await sendConfirmed(controller, '暂停期间独有正文', context: true), isFalse);
    expect(await sendConfirmed(controller, '暂停期间独有正文'), isTrue);
    expect(lastMessages(), hasLength(2));
    expect(archive, saved);
    expect(named('load'), hasLength(numberOfLoads));
    await controller.newTopic();
    await controller.setHistory(true);
    expect(controller.savedTurnCount, 0);
    expect(controller.turns.single.user, project);
    expect(controller.recallEnabled, isFalse);
    expect(archive, isNot(contains('暂停期间独有正文')));
  });

  test('new topic keeps old archive display but failed old-turn withdraw cannot revive old context', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    await controller.setRecall(true);
    expect(await sendConfirmed(controller, project), isTrue);
    final old = controller.turns.single.id;
    await controller.newTopic();
    expect(controller.turns.single.id, old);
    expect(controller.savedTurnCount, 0);
    expect(archive, contains('"epoch":1'));
    failCommit = true;
    await controller.withdraw(old);
    expect(controller.status, contains('撤回未确认'));
    expect(controller.turns, isEmpty);
    expect(controller.recallEnabled, isFalse);
    expect(await sendConfirmed(controller, question, context: true), isFalse);
    expect(await sendConfirmed(controller, question), isTrue);
    expect(lastMessages(), hasLength(2));
    expect(archive, contains(old)); // no false durable deletion claim
  });

  test('withdrawing a correction seals surviving scope across cold reopen', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    await controller.setRecall(true);
    expect(await sendConfirmed(controller, '请记住：北窗展览日期是周二。'), isTrue);
    final old = controller.turns.single;
    expect(await controller.send('刚才说错了，北窗展览日期应该是周三。'), isTrue);
    final correction = controller.turns.singleWhere((turn) => turn.id != old.id);
    await controller.withdraw(correction.id);
    expect(controller.turns.single.id, old.id);
    expect(controller.savedTurnCount, 0);
    expect(archive, contains('周二'));
    expect(archive, isNot(contains(correction.id)));
    controller.dispose();

    final reopened = await open();
    expect(reopened.turns.single.id, old.id);
    expect(reopened.savedTurnCount, 0);
    expect(reopened.evidence, isEmpty);
    expect(await sendConfirmed(reopened, '北窗展览日期是什么？', context: true), isFalse);
    expect(await sendConfirmed(reopened, '北窗展览日期是什么？'), isTrue);
    expect(lastMessages(), hasLength(2));
  });

  test('failed topic CAS remains isolated across resume and does not overwrite old data', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    await controller.setRecall(true);
    expect(await sendConfirmed(controller, project), isTrue);
    final saved = archive;
    failCommit = true;
    await controller.newTopic();
    expect(controller.status, contains('旧历史已隔离'));
    await controller.background();
    await controller.resume();
    expect(controller.turns, isEmpty);
    expect(controller.recallEnabled, isFalse);
    final commits = named('commit').length;
    expect(await sendConfirmed(controller, question, context: true), isFalse);
    expect(await sendConfirmed(controller, question), isTrue);
    expect(lastMessages(), hasLength(2));
    expect(named('commit'), hasLength(commits));
    expect(archive, saved);
  });

  test('malformed archive is never overwritten by ordinary chat; explicit clear repairs', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    controller.dispose();
    archive = '{"schema":1,"epoch":0,"turns":[{"id":"invalid"}],"mind":{}}';
    final saved = archive;
    final reopened = await open();
    expect(reopened.status, contains('历史已隔离'));
    expect(reopened.turns, isEmpty);
    expect(await sendConfirmed(reopened, '这一轮不得覆盖旧档'), isTrue);
    expect(archive, saved);
    expect(named('commit'), isEmpty);
    await reopened.clearHistory();
    expect(reopened.status, '本机历史已清除');
    expect(archive, isEmpty);
    expect(await sendConfirmed(reopened, '清除后新存档'), isTrue);
    expect(archive, contains('清除后新存档'));
  });

  test('late model reply after stop is discarded and not committed', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    pendingChat = Completer<String>();
    chatStarted = Completer<void>();
    final sending = sendConfirmed(controller, '等待取消');
    await chatStarted!.future;
    await controller.stop();
    pendingChat!.complete('已取消的晚到回复');
    expect(await sending, isFalse);
    expect(controller.turns, isEmpty);
    expect(named('cancel'), hasLength(1));
    expect(named('commit'), isEmpty);
  });

  test('stop also suppresses an unconfirmed-request signal for late bridge failure', () async {
    final controller = await open(configureFirst: true);
    pendingChat = Completer<String>();
    chatStarted = Completer<void>();
    var signals = 0;
    const text = '等待期间停止的合成消息';
    final sending = controller.send(text, confirmExternal: true,
      externalEpoch: controller.confirmationEpoch, confirmedText: text,
      onUnconfirmedTextRequest: () => signals++,
    );
    await chatStarted!.future;
    await controller.stop();
    pendingChat!.completeError(PlatformException(code: 'SYNTHETIC_LATE_FAILURE'));
    expect(await sending, isFalse);
    expect(signals, 0);
    expect(controller.turns, isEmpty);
    expect(named('chat'), hasLength(1));
    expect(named('cancel'), hasLength(1));
    expect(named('commit'), isEmpty);
  });

  test('stop racing an archive CAS quarantines late turn before reopen', () async {
    final controller = await open(configureFirst: true);
    await controller.setHistory(true);
    final originalCommit = failCommit;
    final releaseCommit = pendingCommit = Completer<void>();
    commitStarted = Completer<void>();
    chatStarted = Completer<void>();
    pendingChat = Completer<String>();
    final sending = sendConfirmed(controller, project);
    await chatStarted!.future;
    final release = pendingChat!;
    release.complete('迟到回复');
    await commitStarted!.future;
    await controller.stop();
    releaseCommit.complete();
    await controller.pendingWrites;
    expect(await sending, isFalse);
    expect(controller.turns, isEmpty);
    expect(controller.savedTurnCount, 0);
    failCommit = originalCommit;
    final reopened = PerlicaPocketController(now: () => now);
    addTearDown(reopened.dispose);
    await reopened.initialize();
    expect(reopened.turns, isEmpty);
    expect(reopened.savedTurnCount, 0);
  });

  test('initiative needs saved evidence; showing once persists and never calls a model', () async {
    final controller = await open(configureFirst: true);
    await controller.setInitiative(true);
    expect(controller.initiativeCandidate, isNull);
    await controller.setHistory(true);
    expect(controller.initiativeCandidate, isNull);
    expect(await sendConfirmed(controller, project), isTrue);
    final candidate = controller.initiativeCandidate;
    expect(candidate, isNotNull);
    expect(candidate!.needsConfirmation, isTrue);
    expect(await controller.initiativeShown(candidate), isTrue);
    expect(named('chat'), hasLength(1));
    expect(controller.initiativeCandidate, isNull);
    controller.dispose();
    now = now.add(const Duration(days: 1));
    final reopened = await open();
    expect(reopened.initiativeCandidate, isNull);
    expect(named('chat'), hasLength(1));
  });
}
