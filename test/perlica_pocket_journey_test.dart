import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/src/rust/api/provider_config.dart';

// Product-path acceptance, not quality scoring for a scripted model. The real
// controller constructs PocketMind and calls PocketPersona and the real Dart
// bridge. Only Android's channel, native state/CAS, and provider I/O are faked.
const _provider = 'journey-mock-provider';
const _endpoint = 'https://pocket-journey.invalid/v1/chat/completions';
const _model = 'journey-mock-model';
const _fakePocketKey = 'fixture-only-pocket-41f712';
const _ack = '（合成传输占位，不是作品内容。）';

const _premise = '第三遍铃后才过桥';
const _unsigned = '想跟你磨一篇没起名的短篇。收票人岑雾让渡客$_premise。';
const _title = '《空秤灯》';
const _naming = '刚才那篇渡桥短篇就叫$_title。';
const _view = '全篇跟着收票人岑雾的视角';
const _ticket = '留住那张被撕去一角的空票';
const _constraint1 = '${_title}的故事需要$_view。';
const _constraint2 = '${_title}的故事必须$_ticket。';
const _write = '先给我一版${_title}的桥头小段，停在她收票的地方。';
const _draft = '铃响过三回，桥面的白漆又暗下去。岑雾把伞往桥外收了收。\n'
    '“还有人来吗？”渡客把缺角的票搁在铁盘边。\n'
    '“等我把这张空票收了。”她把票翻过来，背面一点墨都没有。';
const _edit = '刚才那版再克制一点';
const _deletedScene = '此版省略了桥头还票的一段';
const _misread = '渡客直接跳到对岸。$_deletedScene。';
const _correct = '我说的是对白，不是删情节';
const _continueWork = '继续$_title，从原草稿收票那里接下去。';
const _oldOpening = '三声铁哨开场';
const _newOpening = '码头秤落地的闷响开场';
const _opening = '${_title}的故事设定为$_oldOpening。';
const _openingCorrection = '更正${_title}的开场，改为$_newOpening。';

const _otherWork = '先插一句，《玻璃报春》的故事目标是让紫铜望远镜只在白昼出现。';
const _otherDraft = '紫铜望远镜迎着白昼立在玻璃房顶，园丁没有碰它。';
const _otherRole = '远町修表匠';
const _otherRolePrompt = '旧钟柜在第七声里开锁';
const _otherModel = 'foreign-luna-fixture-model';
const _otherKeyPreview = 'fixture-only-other-role-aae833';
const _otherEndpoint = 'https://other-role.invalid/v1';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(PerlicaPocketBridge.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _PocketAndroid native;
  late _Journey journey;

  setUp(() {
    native = _PocketAndroid();
    journey = _Journey(native);
    messenger.setMockMethodCallHandler(channel, native.handle);
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('给无名短篇起名：同一次外发保留未起名时的正文', () async {
    final pocket = await journey.openConfigured();
    await journey.send(pocket, _unsigned, includeContext: false);
    final naming = await journey.send(pocket, _naming);

    _expectUserSource(naming, _premise);
  });

  test('刚才那版再克制一点：发送原模型草稿及已同意的两轮约束', () async {
    final pocket = await journey.openConfigured();
    await journey.writeFirstDraft(pocket);
    final edit = await journey.send(pocket, _edit, reply: _misread);

    _expectStoryContext(edit);
  });

  test('第二件作品插话后：点名修改仍取原作品的稿，不取物理最新稿', () async {
    final pocket = await journey.openConfigured();
    await journey.writeFirstDraft(pocket);
    await journey.send(pocket, _otherWork, reply: _otherDraft);
    // This deliberately also exercises an explicit edit phrasing. Turning on
    // draft recall must not make the immediately preceding work the target.
    final edit = await journey.send(pocket, '${_title}刚才那版再改一下，只收一收对白。');

    _expectNoContext(edit, ['玻璃报春', '紫铜望远镜']);
    _expectStoryContext(edit);
  });

  test('自然纠正：我说的是对白，不是删情节，仍指向同一份原稿和约束', () async {
    final pocket = await journey.openConfigured();
    await journey.writeFirstDraft(pocket);
    await journey.send(pocket, _edit, reply: _misread);
    final correction = await journey.send(pocket, _correct);

    _expectStoryContext(correction);
  });

  test('后台→另一 controller 加载同版→明确续写：稿、约束和纠正都在', () async {
    final pocket = await journey.openConfigured();
    await journey.writeFirstDraft(pocket);
    await journey.send(pocket, _edit, reply: _misread);
    await journey.send(pocket, _correct);
    await journey.send(pocket, _otherWork, reply: _otherDraft, includeContext: false);
    await journey.send(pocket, '${_title}的视角约定是什么？', rememberContext: true);
    expect(pocket.contextApproved, isTrue);
    final reopened = await journey.coldReopen(pocket);
    final before = native.calls.length;
    expect(await reopened.send(_continueWork, includeContext: true), isFalse);
    expect(native.calls, hasLength(before), reason: '冷恢复不沿用上次前台外发确认');

    final followedVersion = native.version;
    final continuation = await journey.send(reopened, _continueWork);
    expect(native.commits.last, followedVersion,
        reason: '恢复后的这次写入必须对刚打开的同一存档版本进行 CAS');
    _expectNoContext(continuation, ['玻璃报春', '紫铜望远镜', _deletedScene]);
    _expectUserSource(continuation, _correct);
    _expectStoryContext(continuation);
  });

  test('冷恢复：纠正开场后旧开场不再发送，空票约束仍有效', () async {
    final pocket = await journey.openConfigured();
    await journey.send(pocket, _opening);
    // A second live source for the project cannot prevent an unambiguous
    // correction of the opening. It must not be superseded by that correction.
    await journey.send(pocket, _constraint2);
    await journey.send(pocket, _openingCorrection);
    final reopened = await journey.coldReopen(pocket);
    final corrected = await journey.send(reopened, '${_title}按更正后的开场继续。');

    _expectNoContext(corrected, [_oldOpening]);
    _expectUserSource(corrected, _newOpening);
    _expectUserSource(corrected, _ticket);
  });

  test('独立撤回纠正：撤回内容和被纠正内容都不能复活', () async {
    final pocket = await journey.openConfigured();
    await journey.send(pocket, _opening);
    await journey.send(pocket, _openingCorrection);
    final correctionId = pocket.turns.singleWhere((t) => t.user == _openingCorrection).id;
    await journey.withdraw(pocket, correctionId);
    final reopened = await journey.coldReopen(pocket);
    final request = await journey.send(reopened, '${_title}接着写开场。');

    _expectNoContext(request, [_oldOpening, _newOpening]);
  });

  test('撤回初稿后重开：自然追问不能带出已删的模型内容', () async {
    final pocket = await journey.openConfigured();
    await journey.writeFirstDraft(pocket);
    final draftId = pocket.turns.singleWhere((t) => t.user == _write).id;
    await journey.withdraw(pocket, draftId);
    final reopened = await journey.coldReopen(pocket);
    final request = await journey.send(reopened, _continueWork);

    _expectNoContext(request, ['岑雾把伞往桥外收了收', '背面一点墨都没有']);
  });

  test('独立小佩角色与配置；其他角色信息和密钥不进入 Pocket 请求', () async {
    // Real Luna in-memory role/model state, populated with non-secret canaries.
    // Do not initialize Rust or load a normal role's storage/credentials.
    final library = LunaRustBridge.personaLibrary;
    final originalLibrary = library.value;
    const card = CharacterCardDto(
      id: 'fixture-ordinary-role-not-pocket',
      name: _otherRole,
      remarkName: '',
      description: '',
      characterSetting: _otherRolePrompt,
      openingStatement: '',
      chatStyle: '',
      advancedPrompt: '',
      marks: '',
      avatarPath: '',
      isDefault: true,
      scene: '',
    );
    library.value = const PersonaLibraryDto(
      activeCardId: 'fixture-ordinary-role-not-pocket',
      cards: <CharacterCardDto>[card],
    );
    addTearDown(() => library.value = originalLibrary);
    final normalProvider = LunaRustBridge.providerConfig;
    final oldProvider = normalProvider.value;
    const other = ProviderConfigDto(
      protocol: ApiProtocol.openAiCompatible,
      baseUrl: _otherEndpoint,
      primaryModel: _otherModel,
      models: <ModelCatalogEntry>[],
      hasApiKey: true,
      apiKeyPreview: _otherKeyPreview,
      contextLength: 8192,
      contextThreshold: 4096,
      reasoningEffort: ReasoningEffort.off,
    );
    normalProvider.value = other;
    addTearDown(() => normalProvider.value = oldProvider);

    final pocket = await journey.openConfigured();
    await journey.send(pocket, _constraint1, includeContext: false);
    final contextOff = await journey.send(pocket, '  ${_title}里的岑雾是谁？  ',
        includeContext: false);
    final contextOn = await journey.send(pocket, '${_title}的视角约定是什么？');
    expect(contextOff.messages, hasLength(2));
    expect(contextOn.includeContext, isTrue);
    _expectUserSource(contextOn, _view);
    expect(native.configuredTarget, (_provider, _endpoint, _model));
    expect(LunaRustBridge.activeCharacterCard, card);
    expect(LunaRustBridge.providerConfig.value, other);
    for (final request in native.requests) {
      for (final marker in [
        card.id, _otherRole, _otherRolePrompt, _otherModel, _otherKeyPreview,
        _otherEndpoint, _fakePocketKey, 'apiKey', 'sourceTurnId',
      ]) {
        expect(request.envelope, isNot(contains(marker)),
            reason: '小佩 ${request.id} 不得跨角色或携带本地凭据/标识字段');
      }
    }
    expect(native.archive, isNot(contains(_fakePocketKey)));
    final beforeBlocked = native.calls.length;
    final savedVersion = native.version;
    const keyText = '$_title：密钥是 fixture-explicit-field-5c72';
    final accepted = await pocket.send(keyText,
      confirmExternal: true,
      externalEpoch: pocket.confirmationEpoch,
      confirmedText: keyText,
      includeContext: true,
    );
    expect(accepted, isFalse);
    expect(native.calls, hasLength(beforeBlocked), reason: '含凭据字段的正文不得调用 native');
    expect(native.version, savedVersion, reason: '拒收的正文也不得落档');
  });
}

void _expectStoryContext(_ChatRequest request) {
  final drafts = request.context.where((m) => m['content']!.contains(_draft)).toList();
  final defects = [
    if (!request.includeContext) '未标明本轮旧上下文授权',
    if (drafts.length != 1) '没有且仅有一份完整初稿',
    if (drafts.any((m) => m['role'] != 'assistant' ||
        !m['content']!.contains('模型草案') || !m['content']!.contains('不是用户事实')))
      '模型草稿角色或非用户事实的来源标签不正确',
    if (!_hasUserSource(request, _view)) '缺原视角约束',
    if (!_hasUserSource(request, _ticket)) '缺空票约束',
  ];
  expect(defects, isEmpty, reason: '「${request.question}」的实际历史区：${request.context}');
}

bool _hasUserSource(_ChatRequest request, String text) => request.context
    .any((m) => m['role'] == 'user' && m['content']!.contains(text));

void _expectUserSource(_ChatRequest request, String text) {
  expect(_hasUserSource(request, text), isTrue,
      reason: '「${request.question}」必须从旧的用户资料区带上「$text」，'
          '不能靠重复本次问题、系统提示或伪模型回答。实际历史区：${request.context}');
}

void _expectNoContext(_ChatRequest request, List<String> forbidden) {
  for (final marker in forbidden) {
    expect(request.messages.map((m) => m['content']).join('\n'),
        isNot(contains(marker)), reason: '「${request.question}」不应发送「$marker」。');
  }
}

class _Journey {
  _Journey(this.native);

  final _PocketAndroid native;
  // Mind uses the wall clock for age checks; even after the fake next day its
  // recorded timestamps must not be in the future relative to the real clock.
  DateTime now = DateTime.now().subtract(const Duration(days: 3));

  Future<PerlicaPocketController> _open() async {
    final pocket = PerlicaPocketController(now: () => now);
    addTearDown(pocket.dispose);
    await pocket.initialize();
    return pocket;
  }

  Future<PerlicaPocketController> openConfigured() async {
    final pocket = await _open();
    expect(pocket.ready, isFalse, reason: '未配置不得自动发送');
    await pocket.configure(provider: _provider, endpoint: _endpoint,
      model: _model, apiKey: _fakePocketKey, consent: true,
    );
    await pocket.setHistory(true);
    await pocket.setRecall(true);
    expect(native.calls, ['status', 'configure', 'preferences', 'load', 'preferences']);
    expect(pocket.ready, isTrue);
    expect(pocket.historyEnabled, isTrue);
    expect(pocket.recallEnabled, isTrue);
    return pocket;
  }

  Future<void> writeFirstDraft(PerlicaPocketController pocket) async {
    await send(pocket, _unsigned, includeContext: false);
    await send(pocket, _naming);
    await send(pocket, _constraint1);
    await send(pocket, _constraint2);
    await send(pocket, _write, reply: _draft);
  }

  Future<_ChatRequest> send(PerlicaPocketController pocket, String question, {
    bool includeContext = true,
    bool rememberContext = false,
    String reply = _ack,
  }) async {
    now = now.add(const Duration(milliseconds: 100));
    final revision = native.revision;
    final version = native.version;
    final before = native.calls.length;
    final beforeRequests = native.requests.length;
    final beforeRejections = native.rejections.length;
    final beforeCommits = native.commits.length;
    final grant = pocket.confirmationEpoch;
    expect(grant, isNotNull);
    native.nextReply = reply;
    final preview = includeContext ? pocket.savedContextPreview(question) : null;
    if (includeContext && preview == null) {
      // Expected on a new/withdrawn topic or an unrelated request. Simulate
      // an explicit choice to send only the question, not a silent fallback.
      expect(await pocket.send(question, includeContext: true, confirmExternal: true,
          externalEpoch: grant, confirmedText: question), isFalse);
      expect(native.requests, hasLength(beforeRequests));
    }
    final accepted = await pocket.send(question,
      confirmExternal: true,
      externalEpoch: grant,
      confirmedText: question,
      includeContext: preview != null,
      confirmedSavedContext: preview,
      rememberExternal: rememberContext,
    );
    expect(native.rejections.skip(beforeRejections), isEmpty,
        reason: '「$question」必须符合 native 的 revision、archive CAS 和 chat 参数约束');
    expect(native.calls.skip(before).where((m) => m == 'chat'), hasLength(1),
        reason: '「$question」必须真的发起一次新的 chat；状态 ${pocket.status}');
    final captured = native.requests.skip(beforeRequests);
    expect(captured, hasLength(1), reason: '「$question」必须得到一个本轮请求（不得重用上轮）');
    final request = captured.single;
    expect(request.revision, revision);
    expect(native.requests.take(beforeRequests).map((r) => r.id), isNot(contains(request.id)));
    expect(request.messages.last, {'role': 'user', 'content': question});
    expect(request.messages.first['role'], 'system');
    final system = request.messages.where((m) => m['role'] == 'system').single;
    expect(system['content'], contains('你是佩丽卡（小佩）'));
    expect(system['content'], contains('模型草案只是待修改的创作材料'));
    if (preview == null) {
      expect(request.includeContext, isFalse);
      expect(request.messages, hasLength(2));
    } else {
      expect(request.context, [for (final row in preview.rows)
        {'role': row['role']!, 'content': row['text']!}]);
    }
    // Receipt/commit are prerequisites only. Never inspect a fake final reply
    // as evidence that the user's underlying writing request was understood.
    expect(accepted, isTrue, reason: '「$question」的传输与存档须确认：${pocket.status}');
    expect(native.commits.skip(beforeCommits), [version]);
    expect(native.version, version + 1);
    return request;
  }

  Future<PerlicaPocketController> coldReopen(PerlicaPocketController pocket) async {
    final before = native.calls.length;
    final version = native.version;
    final uses = native.loads.length;
    final bytes = native.archive;
    await pocket.pendingWrites;
    await pocket.background();
    expect(pocket.confirmationEpoch, isNull);
    pocket.dispose();
    now = now.add(const Duration(days: 1));
    final reopened = await _open();
    expect(reopened, isNot(same(pocket)));
    expect(native.calls.skip(before), ['status', 'load'],
        reason: '重开只读取同一 native 存档，不得重发历史');
    expect(native.loads.skip(uses), [(version, bytes)]);
    expect(reopened.historyEnabled, isTrue);
    expect(reopened.recallEnabled, isTrue);
    expect(reopened.contextApproved, isFalse,
        reason: '保留历史许可不等于沿用旧前台外发确认；下次发送重新明确授权');
    return reopened;
  }

  Future<void> withdraw(PerlicaPocketController pocket, String id) async {
    final before = native.calls.length;
    final version = native.version;
    await pocket.withdraw(id);
    expect(native.calls.skip(before), ['commit'], reason: '撤回须本地持久化，不调用模型');
    expect(native.version, version + 1);
    expect(pocket.turns.map((t) => t.id), isNot(contains(id)));
    expect(native.archive, isNot(contains(id)));
  }
}

class _ChatRequest {
  _ChatRequest(this.id, this.revision, this.includeContext, this.messages, this.envelope);

  final String id;
  final String revision;
  final bool includeContext;
  final List<Map<String, String>> messages;
  final String envelope;

  String get question => messages.last['content']!;
  List<Map<String, String>> get context => messages.sublist(1, messages.length - 1);
}

class _PocketAndroid {
  final calls = <String>[];
  final requests = <_ChatRequest>[];
  final rejections = <String>[];
  final commits = <int>[];
  final loads = <(int, String)>[];
  var _revision = 0;
  int version = 0;
  String archive = '';
  bool history = false;
  bool recall = false;
  bool initiative = false;
  (String, String, String)? configuredTarget;
  String? nextReply;

  String get revision => 'pocket-journey-r$_revision';

  Map<String, Object?> _status() => {
    'configured': configuredTarget != null,
    'provider': configuredTarget?.$1 ?? '',
    'endpoint': configuredTarget?.$2 ?? '',
    'model': configuredTarget?.$3 ?? '',
    'revision': revision,
    'history': history,
    'recall': recall,
    'initiative': initiative,
  };

  Never _reject(String reason, {String code = 'POCKET_INVALID'}) {
    rejections.add(reason);
    throw PlatformException(code: code, message: reason);
  }

  Map<Object?, Object?> _exact(Object? value, Set<String> keys) {
    if (value is! Map<Object?, Object?> || value.length != keys.length ||
        !keys.every(value.containsKey)) {
      _reject('method arguments do not have the exact required fields: $keys');
    }
    return value;
  }

  Future<Object?> handle(MethodCall call) async {
    calls.add(call.method);
    if (call.method == 'status') {
      if (call.arguments != null) _reject('status is argument-free');
      return _status();
    }
    final keys = switch (call.method) {
      'configure' => {'revision', 'provider', 'endpoint', 'model', 'apiKey', 'consent'},
      'preferences' => {'revision', 'history', 'recall', 'initiative'},
      'load' => {'revision'},
      'commit' => {'revision', 'version', 'data'},
      'chat' => {'revision', 'id', 'messages', 'consent', 'includeContext'},
      _ => _reject('unexpected method on pocket channel: ${call.method}'),
    };
    final args = _exact(call.arguments, keys);
    if (args['revision'] != revision) _reject('stale permission revision', code: 'POCKET_STALE');
    switch (call.method) {
      case 'configure':
        if (args['consent'] != true || args['apiKey'] != _fakePocketKey ||
            args['provider'] != _provider || args['endpoint'] != _endpoint ||
            args['model'] != _model) {
          _reject('configure must use only the consented synthetic Pocket target');
        }
        configuredTarget = (args['provider']! as String, args['endpoint']! as String, args['model']! as String);
        recall = initiative = false;
        _revision++;
        return _status();
      case 'preferences':
        if (configuredTarget == null || args['history'] is! bool ||
            args['recall'] is! bool || args['initiative'] is! bool) {
          _reject('invalid preferences');
        }
        history = args['history']! as bool;
        recall = args['recall']! as bool;
        initiative = args['initiative']! as bool;
        _revision++;
        return _status();
      case 'load':
        if (!history) _reject('history not enabled', code: 'POCKET_HISTORY_DISABLED');
        loads.add((version, archive));
        return {'version': version, 'data': archive};
      case 'commit':
        if (!history) _reject('history not enabled', code: 'POCKET_HISTORY_DISABLED');
        if (args['version'] is! int || args['version'] != version) {
          _reject('stale archive version', code: 'POCKET_STALE');
        }
        final data = args['data'];
        if (data is! String || utf8.encode(data).length > PerlicaPocketBridge.maxArchiveBytes ||
            (data.isNotEmpty && jsonDecode(data) is! Map<String, dynamic>)) {
          _reject('invalid archive');
        }
        commits.add(version);
        archive = data;
        return {'version': ++version};
      case 'chat':
        return _chat(args);
      default:
        return _reject('unexpected method on pocket channel: ${call.method}');
    }
  }

  Map<String, Object?> _chat(Map<Object?, Object?> args) {
    if (configuredTarget == null || args['consent'] != true) {
      _reject('no configured and consented Pocket provider');
    }
    final id = args['id'];
    final includeContext = args['includeContext'];
    final source = args['messages'];
    if (id is! String || id.isEmpty || id.length > 128 ||
        includeContext is! bool || source is! List<Object?> ||
        source.length < 2 || source.length > 64) {
      _reject('invalid chat ID, context flag or message count');
    }
    final allowsContext = includeContext && history && recall;
    final messages = <Map<String, String>>[];
    var length = 0;
    for (final (index, row) in source.indexed) {
      final message = _exact(row, {'role', 'content'});
      final role = message['role'];
      final content = message['content'];
      if (role is! String || !{'system', 'user', 'assistant'}.contains(role) ||
          content is! String || content.isEmpty) {
        _reject('invalid message role or content');
      }
      if ((role == 'system') != (index == 0) ||
          (index == source.length - 1 && role != 'user')) {
        _reject('invalid message framing');
      }
      final bytes = utf8.encode(content).length;
      length += bytes;
      if (bytes > 64 * 1024 || length > 256 * 1024) _reject('oversized messages');
      messages.add(Map<String, String>.unmodifiable({'role': role, 'content': content}));
    }
    if (!allowsContext && messages.length != 2) _reject('unauthorized prior messages');
    final response = nextReply;
    nextReply = null;
    if (response == null) _reject('unexpected/retried chat with no prepared transport reply');
    requests.add(_ChatRequest(id, revision, includeContext, List.unmodifiable(messages), jsonEncode(args)));
    return {'id': id, 'text': response};
  }
}
