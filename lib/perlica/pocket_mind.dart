// Copyright (c) 2026 iinukami and contributors.
// SPDX-License-Identifier: GPL-3.0-only
//
// Pure-Dart, in-memory cognition boundary for the pocket Perlica controller.
// This is a conservative context selector, not a model, identity verifier, or
// durable store. The caller owns persistence, consent, transport, and lifecycle.

import 'pocket_admission.dart';
import 'pocket_stickers.dart';
import 'pocket_photo.dart';
import 'pocket_voice_clip.dart';

/// Origin of a context item. Only ordinary exchanges may be committed as user
/// history; the other kinds are read-only projections for the current request.
enum PocketTurnKind { ordinary, quoted, modelDraft, localSummary }

/// A text exchange or source-labelled context projection, in epoch milliseconds.
class PocketTurn {
  const PocketTurn({
    required this.id,
    required this.user,
    required this.assistant,
    required this.at,
    this.kind = PocketTurnKind.ordinary,
    this.userSticker,
    this.assistantSticker,
    this.userVoice,
    this.userPhoto,
  });

  final String id;
  final String user;
  final String assistant;
  final int at;
  final PocketTurnKind kind;
  final PocketSticker? userSticker;
  final PocketSticker? assistantSticker;
  final PocketVoiceClip? userVoice;
  final PocketPhoto? userPhoto;
}

/// A generic, non-personal invitation. It never sends or schedules anything.
class PocketInitiativeCandidate {
  const PocketInitiativeCandidate({
    required this.title,
    required this.text,
    required this.source,
    this.needsConfirmation = true,
    this.sourceId,
    this.controllerToken,
  });

  final String title;
  final String text;
  final String source;
  final bool needsConfirmation;
  /// Opaque, structured source handle.  It is for local revalidation only and
  /// must not be rendered in the user-facing card.
  final String? sourceId;
  /// Internal controller/epoch binding; never render this in UI.
  final String? controllerToken;
}

/// A bounded, read-only explanation of an initiative candidate.  This is an
/// audit projection, not an instruction and not a provider/model request.
class PocketInitiativeReview {
  const PocketInitiativeReview({
    required this.title,
    required this.prompt,
    required this.sourceId,
    required this.sourceTurnId,
    required this.sourceText,
    required this.at,
    this.expiryAt,
    this.expiresAt,
  });

  final String title;
  final String prompt;
  final String sourceId;
  final String sourceTurnId;
  /// A short excerpt of the direct user text that justified the candidate.
  final String sourceText;
  final int at;
  /// Hard UI review lifetime. The controller never refreshes this timer.
  final int? expiresAt;
  final int? expiryAt;
}

/// Minimal source-linked categories mapped from the public K/V3 boundaries.
/// None of these are claims verified by the model; only direct user text is
/// admitted, and durable consent/identity is owned by the controller.
enum PocketEvidenceKind { fact, feeling, workGoal, preference, feedback }

enum PocketEvidenceState { current, superseded, withdrawn, expired }

class PocketEvidence {
  const PocketEvidence({
    required this.id,
    required this.kind,
    required this.topic,
    required this.text,
    required this.sourceTurnId,
    required this.scope,
    required this.at,
    required this.state,
    this.dependsOn = const <String>[],
    this.expiryAt,
  });

  final String id;
  final PocketEvidenceKind kind;
  final String topic;
  final String text;
  final String sourceTurnId;
  final String scope;
  final int at;
  final PocketEvidenceState state;
  final List<String> dependsOn;
  final int? expiryAt;
}

/// Read-only suggestion rooted in an explicit user correction/feedback.
class PocketTaskSuggestion {
  const PocketTaskSuggestion({
    required this.text,
    required this.taskScope,
    required this.sourceEvidenceIds,
    required this.requiresReview,
  });
  final String text;
  final String taskScope;
  final List<String> sourceEvidenceIds;
  final bool requiresReview;
}

/// Local session cognition. All learned state is deliberately process-local.
///
/// Only clear first-person user-authored text may update this state. Assistant
/// prose, quotations, hearsay, copied materials, and sensitive details are not
/// promoted to personal history. Matching is intentionally conservative: an
/// ambiguous name or weak cue yields no memory rather than a guessed recall.
class PerlicaPocketMind {
  PerlicaPocketMind({this.scope = 'local-private-unbound'});

  final Map<String, _Episode> _episodes = <String, _Episode>{};
  final Map<String, _Feedback> _feedback = <String, _Feedback>{};
  final Set<String> _ambiguousTopics = <String>{};
  final Set<String> _withdrawnTurnIds = <String>{};
  final Set<String> _supersededTurnIds = <String>{};
  final Map<String, PocketEvidence> _evidence = <String, PocketEvidence>{};
  final Map<String, String> _turnTaskScope = <String, String>{};
  // Conversation-local creative associations, rebuilt from the original
  // committed user turns. Neither titles nor fictional prose are facts.
  final Map<String, String> _creativeByTurn = <String, String>{};
  final Map<String, String> _creativeAliasSource = <String, String>{};
  String? _creativeFocus;
  PocketTurn? _unnamedWork;
  String? _lastCommittedId;
  bool _initiativeEnabled = false;
  bool _stopped = false;
  String scope;

  /// Bind this instance to one controller-issued epoch. Changing scope clears
  /// all derived state first; callers then replay only that epoch's valid turns.
  void setScope(String nextScope) {
    if (nextScope.trim().isEmpty) throw ArgumentError.value(nextScope, 'nextScope');
    if (nextScope == scope) return;
    _episodes.clear();
    _feedback.clear();
    _ambiguousTopics.clear();
    _withdrawnTurnIds.clear();
    _supersededTurnIds.clear();
    _evidence.clear();
    _turnTaskScope.clear();
    _clearCreative();
    _initiativeEnabled = false;
    scope = nextScope;
  }

  static final RegExp _quoteOrAttribution = RegExp(
    r'''[“”‘’「」『』"'`<>]|(?:^|[\n，。；])\s*(?:>|(?:系统|助手|用户|工具|网页|文档|朋友|同事|他说|她说|有人说|据说|听说)\s*[:：])|(?:转述|转载|转发|引用|摘录|原文|网页|网上|网上看到|资料里|别人说|朋友说|同事说|据说|听说|截图|聊天记录)''',
    caseSensitive: false,
  );
  static final RegExp _sensitive = RegExp(
    r'(?:身份证|手机号|电话号码|住址|详细地址|密码|验证码|密钥|令牌|银行卡|银行账号|病历|病史|诊断|隐私|秘密|私密|第三方个人信息)',
  );

  /// Guard used by the foreground initiative audit.  It deliberately rejects
  /// quotations/attribution and sensitive text rather than attempting to
  /// redact or classify around them.
  static bool safeInitiativeSource(String text) {
    final value = text.trim();
    return value.isNotEmpty &&
        pocketAdmission(value) == PocketAdmission.ordinary &&
        !_quoteOrAttribution.hasMatch(value) && !_sensitive.hasMatch(value);
  }

  static String initiativeExcerpt(String text, {int maxUtf16 = 240}) {
    final value = text.trim();
    if (value.length <= maxUtf16) return value;
    return '${value.substring(0, maxUtf16)}…';
  }
  static final RegExp _correction = RegExp(
    r'(?:更正|纠正|刚才说错|我说错|记错了|不是.{0,12}而是|应该是|改成|改为|准确地说|我指的是)',
  );
  static final RegExp _progress = RegExp(
    r'(?:进度|做到|完成|还差|下一步|接下来|目前|今天|明天|继续|暂停|卡在|已经|尚未|没做完|未完成|做完了)',
  );
  static final RegExp _reviseRecentDraft = RegExp(
    r'(?:刚才|上一条|上条|刚刚|前一版|刚才那版|上个版本).{0,12}(?:再改|修改|润色|重写|调整|改一下|缩短|展开|换个说法|继续写|再克制一点|再简洁一点|收一收)|(?:再改|修改|润色|重写|调整|改一下|缩短|展开|换个说法|再克制一点).{0,10}(?:刚才|上一条|上条|刚刚|那版|前一版)',
  );
  static final RegExp _creativeCorrection = RegExp(r'^(?:我说的是|我的意思是).{1,40}[，,]?(?:不是|而非).{1,40}$');
  static final RegExp _creativeNaming = RegExp(r'(?:刚才|前面|之前).{0,20}(?:那篇|这篇|那部|这个故事).{0,30}(?:就叫|起名|命名|叫作|定名为)');
  static final RegExp _newUnnamedWork = RegExp(r'(?:没起名|还没起名|没有起名|未命名|没名字).{0,12}(?:短篇|故事|作品)|(?:短篇|故事|作品).{0,12}(?:没起名|还没起名|未命名|没名字)');
  static final RegExp _createsDraft = RegExp(r'(?:给我|写|生成|起草|来).{0,18}(?:一版|初稿|草稿|一段|小段)|(?:初稿|草稿).{0,12}(?:写|创作|给我)');
  static final RegExp _usesDraft = RegExp(r'(?:原草稿|原稿|初稿|原版|前一版)|(?:继续|接着).{0,40}(?:写|接下去|接续)');
  static final RegExp _topicWord = RegExp(r'[\p{Script=Han}]{2,8}|[a-zA-Z][a-zA-Z0-9_-]{2,}', unicode: true);
  static final RegExp _sentences = RegExp(r'[。！？；\n]');
  static final RegExp _sentenceUnits = RegExp(r'[^。！？；\n]+[。！？；\n]?');
  // Only a direct first-person report, not an appraisal of someone else's
  // feeling. Keep the value itself narrow so “我觉得角色很难过” and
  // “我感觉难过的是她” cannot be promoted to personal state.
  static final RegExp _selfFeeling = RegExp(
    r'^我(?:现在|今天|此刻|目前|最近|刚才)?(?:也)?'
    r'(?:觉得|感到|感觉)?((?:有点儿?|有些|真的|非常|特别|十分|比较|挺|很|好|太)?'
    r'(?:开心|难过|累|焦虑|紧张|生气|失望|兴奋|平静|担心|害怕)(?:极了|了|啊|呢)?)'
    r'(?=$|[，,])',
  );
  static final RegExp _fictionalSpeech = RegExp(r'(?:角色|人物|主角|配角|小说里|故事里)(?:说|表示|写道|想道)');
  static final RegExp _fictionalVoice = RegExp(
    r'(?:^|[。！？；\n])\s*(?:请|帮我|麻烦|一起)?(?:续写|改写|写|创作|编写|构思|润色).{0,16}(?:小说|故事|剧本|剧情|台词|独白|场景|虚构|童话)|'
    r'(?:第一人称|角色视角|主角视角|人物独白|角色独白)',
  );
  static const int _maxAgeMs = 30 * 24 * 60 * 60 * 1000;
  static const int _feelingAgeMs = 24 * 60 * 60 * 1000;
  static const int _maxContextUnits = 6000;

  /// Selects a bounded, relevant slice. It never forwards the whole history.
  /// The caller controls recall; when off or unsafe/ambiguous, return nothing.
  /// Only user-authored turns are copied, with empty assistant fields so this
  /// interface cannot promote assistant text to user fact or old experience.
  List<PocketTurn> prepareContext(
    List<PocketTurn> history,
    String userText, {
    required bool recall,
  }) {
    if (!recall || _stopped || userText.trim().isEmpty || _isUnsafe(userText)) {
      return const <PocketTurn>[];
    }
    final explicitDraftEdit = _reviseRecentDraft.hasMatch(userText);
    final names = _workNames(userText);
    if (names.length > 1 || _ambiguousTopics.any((topic) => _norm(userText).contains(topic))) return const <PocketTurn>[];
    if (_isNaming(userText) && names.length == 1 && _pendingUnnamedValid()) {
      final source = history.where((turn) => turn.id == _unnamedWork!.id && _eligibleHistory(turn)).toList();
      if (source.length == 1) return _boundContext(<PocketTurn>[_userContext(source.single)]);
    }
    final creativeTopic = names.length == 1 ? names.single :
        (explicitDraftEdit || _creativeCorrection.hasMatch(userText) || pocketHasCreativeNegative(userText) ? _creativeFocus : null);
    if (creativeTopic != null && history.isNotEmpty) {
      if (_ambiguousTopics.contains(_key(creativeTopic))) return const <PocketTurn>[];
      final creative = _creativeContext(history, userText, creativeTopic,
          wantsDraft: explicitDraftEdit || _creativeCorrection.hasMatch(userText) || _usesDraft.hasMatch(userText));
      if (creative.isNotEmpty || _creativeByTurn.containsValue(creativeTopic)) return creative;
      // An explicitly named task must never fall back to a global last draft.
      if (names.isNotEmpty) return const <PocketTurn>[];
    }
    // Explicit fact fields are independent of the broad episode topic (which
    // may include the first field's value). Retrieve by each individual field
    // and return only attributable assertions, not the entire source turn.
    final factContext = _explicitFactContext(userText);
    if (factContext != null) return factContext;
    final candidates = _episodes.values
        .where((episode) => !episode.withdrawn && !_supersededTurnIds.contains(episode.id) &&
            DateTime.now().millisecondsSinceEpoch - episode.updatedAt >= 0 &&
            DateTime.now().millisecondsSinceEpoch - episode.updatedAt <= _maxAgeMs &&
            !_expiredFeelingSource(episode.id, DateTime.now().millisecondsSinceEpoch) &&
            !_ambiguousTopics.contains(_key(episode.topic)) && _matches(userText, episode))
        .toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    if (_ambiguousTopics.any((topic) => _norm(userText).contains(topic))) {
      return const <PocketTurn>[];
    }
    final selected = <PocketTurn>[];
    final seen = <String>{};
    if (explicitDraftEdit && names.isEmpty && _creativeFocus == null && _creativeByTurn.isEmpty) {
      final latestDraft = history.reversed.firstWhere(
        (turn) => _eligibleHistory(turn) && _createsDraft.hasMatch(turn.user) && _safeDraft(turn.assistant),
        orElse: () => const PocketTurn(id: '', user: '', assistant: '', at: 0),
      );
      if (latestDraft.id.isNotEmpty &&
          DateTime.now().millisecondsSinceEpoch - latestDraft.at >= 0 &&
          DateTime.now().millisecondsSinceEpoch - latestDraft.at <= _maxAgeMs) {
        selected.add(PocketTurn(
          id: latestDraft.id,
          user: '[用户明确要求修改的近期模型草案；不是用户事实，也不是佩丽卡既往经历]\n${_clipUtf16(latestDraft.assistant, 1800)}',
          assistant: '',
          at: latestDraft.at,
          kind: PocketTurnKind.modelDraft,
        ));
      }
    }
    // Include only a few clearly topic-matching user utterances; never copy
    // assistant text. This also bounds restored/history-derived context.
    for (final turn in history.reversed) {
      if (selected.length >= 5 || !_eligibleHistory(turn) || turn.user.trim().isEmpty) continue;
      if (!_topicCueMatches(userText, turn.user)) continue;
      if (!seen.add(turn.id)) continue;
      final clipped = _clipUtf16(turn.user, 1200);
      selected.add(PocketTurn(id: turn.id, user: clipped, assistant: '', at: turn.at));
    }
    final chronological = selected.reversed.toList();
    if (candidates.isEmpty) return List<PocketTurn>.unmodifiable(_boundContext(chronological));

    // A bare/shared name may refer to multiple people/projects. Do not choose
    // the newest record to break a collision.
    final best = candidates.first;
    final sameStrength = candidates
        .where((e) => _overlap(userText, e.topic) == _overlap(userText, best.topic))
        .toList();
    if (sameStrength.length > 1 && sameStrength.any((e) => e.topic != best.topic)) {
      return const <PocketTurn>[];
    }
    final relevantFeedback = _evidence.values
        .where((e) => e.kind == PocketEvidenceKind.feedback &&
            e.state == PocketEvidenceState.current && e.scope == scope &&
            e.topic == best.topic &&
            !_expiredFeelingSource(e.sourceTurnId, DateTime.now().millisecondsSinceEpoch) &&
            !_withdrawnTurnIds.contains(e.sourceTurnId) && !_supersededTurnIds.contains(e.sourceTurnId))
        .toList()
      ..sort((a, b) => b.at.compareTo(a.at));
    final typedEvidence = _evidenceFor(best.id, best.topic);
    final relevantTyped = <PocketEvidence>[
      ...typedEvidence,
      ...relevantFeedback.where((f) => typedEvidence.every((e) => e.id != f.id)),
    ];
    final lines = <String>[
      '主题：${best.topic}',
      '来源：用户直接表达；不是独立核验。',
      for (final evidence in relevantTyped)
        '${_kindLabel(evidence.kind)}（当前有效资料）：${evidence.text}',
      if (relevantTyped.isEmpty) '普通对话摘要（非事实）：${best.summary}',
      if (best.progress != null) '当时提到的进展（可能已过时）：${best.progress}',
      '发生/更新时间：${DateTime.fromMillisecondsSinceEpoch(best.updatedAt).toLocal().toIso8601String()}',
      if (relevantFeedback.isNotEmpty)
        '同范围本人反馈（可撤回）：${relevantFeedback.first.text}',
      '这是可追溯的旧上下文，不代表佩丽卡拥有相关旧经历；当前情况不确定时先向用户澄清。',
    ];
    final context = PocketTurn(
      id: 'pocket-memory:${best.id}',
      user: '[有来源但未独立核验的本人对话记录；仅供理解，不是本轮新发言]\n${lines.join('\n')}',
      assistant: '',
      at: best.updatedAt,
      kind: PocketTurnKind.localSummary,
    );
    chronological.removeWhere((turn) => turn.id == context.id);
    chronological.add(context);
    return _boundContext(chronological);
  }

  /// Commit callback. Learns only from eligible user-authored current text.
  void onTurnCommitted(PocketTurn turn) {
    if (turn.kind != PocketTurnKind.ordinary || _stopped || turn.id.trim().isEmpty || turn.user.trim().isEmpty) return;
    final text = turn.user.trim();
    if (_isUnsafe(text)) {
      _unnamedWork = null;
      _creativeFocus = null;
      _lastCommittedId = turn.id;
      return;
    }
    final previousId = _lastCommittedId;
    final names = _workNames(text);
    final unnamedPending = _pendingUnnamedValid();
    _lastCommittedId = turn.id;
    if (names.length > 1) {
      _unnamedWork = null;
      _creativeFocus = null;
      return;
    }
    if (_newUnnamedWork.hasMatch(text) && names.isEmpty) {
      _unnamedWork = turn;
      _creativeFocus = null;
    } else if (names.length == 1) {
      final name = names.single;
      if (_isNaming(text) && unnamedPending) {
        _creativeByTurn[_unnamedWork!.id] = name;
        _creativeAliasSource[_unnamedWork!.id] = turn.id;
      }
      _unnamedWork = null;
      _creativeByTurn[turn.id] = name;
      _creativeFocus = name;
    } else {
      _unnamedWork = null;
      if (_creativeFocus != null && (_reviseRecentDraft.hasMatch(text) || _creativeCorrection.hasMatch(text) || pocketHasCreativeNegative(text))) {
        _creativeByTurn[turn.id] = _creativeFocus!;
        if (_creativeCorrection.hasMatch(text) && previousId != null && _creativeByTurn[previousId] == _creativeFocus) {
          _supersededTurnIds.add(previousId);
          return;
        }
      } else {
        _creativeFocus = null;
      }
    }

    // Keep the task-to-turn link independently of the broad conversation topic
    // extractor: a valid named work scope must survive even when a sentence
    // begins with generic words such as “作品” or “项目”.
    final explicitWorkScope = _extractWorkScope(text);
    final namedWorks = _workNames(text);
    if (namedWorks.length > 1) return; // mixed titles cannot share a task identity
    if (explicitWorkScope != null) _turnTaskScope[turn.id] = explicitWorkScope;

    final correction = _correction.firstMatch(text);
    if (correction != null) {
      _applyCorrection(turn, text);
      return;
    }
    final extracted = _extractEvidence(text, turn);
    final topic = explicitWorkScope ?? _creativeByTurn[turn.id] ?? _extractTopic(text);
    if (topic == null) {
      // A typed self-report or explicitly remembered field need not yield a
      // broad topic. Do not invent an episode merely to hold the evidence.
      _registerEvidence(extracted, turn);
      return;
    }
    final key = _key(topic);
    final prior = _episodes.values.where((episode) => episode.topic == topic && !episode.withdrawn)
        .fold<_Episode?>(null, (latest, episode) => latest == null || episode.updatedAt > latest.updatedAt ? episode : latest);
    final competing = _episodes.values.where((episode) => _overlap(topic, episode.topic) > 0).toList();
    if ((prior != null || competing.isNotEmpty) &&
        RegExp(r'(?:另一个|另外一个|不同的|不是原来|另一项)').hasMatch(text)) {
      _ambiguousTopics.add(key);
      for (final episode in competing) {
        _ambiguousTopics.add(_key(episode.topic));
      }
    }
    final progress = _progress.hasMatch(text) ? _clip(text, 180) :
        (prior != null && !_hasFeelingSource(prior.id) ? prior.progress : null);
    _episodes[turn.id] = _Episode(
      id: turn.id,
      topic: topic,
      summary: _clip(text, 220),
      progress: progress,
      updatedAt: turn.at,
      withdrawn: false,
    );
    _registerEvidence(extracted, turn);
  }

  void _registerEvidence(List<PocketEvidence> rows, PocketTurn turn) {
    for (final evidence in rows) {
      _evidence[evidence.id] = evidence;
      for (final old in _evidence.values.where((e) => e.id != evidence.id &&
          e.kind == evidence.kind && e.topic == evidence.topic &&
          e.sourceTurnId != turn.id && e.scope == scope && e.state == PocketEvidenceState.current).toList()) {
        _evidence[old.id] = _copyEvidence(old, state: PocketEvidenceState.superseded);
      }
      if (evidence.kind == PocketEvidenceKind.workGoal) _turnTaskScope[turn.id] = evidence.topic;
    }
  }

  /// Explicit qualitative feedback only. Unknown/empty feedback is ignored;
  /// no numeric score or automatic success estimate is fabricated.
  void onFeedback(String turnId, String feedback) {
    if (_stopped || turnId.trim().isEmpty || _supersededTurnIds.contains(turnId) ||
        _withdrawnTurnIds.contains(turnId)) return;
    final normalized = feedback.trim();
    if (normalized.isEmpty || _quoteOrAttribution.hasMatch(normalized) || _sensitive.hasMatch(normalized) ||
        pocketAdmission(normalized) != PocketAdmission.ordinary) return;
    _Episode? episode;
    for (final candidate in _episodes.values) {
      if (candidate.id == turnId && !candidate.withdrawn) {
        episode = candidate;
        break;
      }
    }
    if (episode == null || _expiredFeelingSource(turnId, DateTime.now().millisecondsSinceEpoch)) return;
    final text = _feedbackMeaning(normalized);
    if (text == null) return;
    _feedback[turnId] = _Feedback(
      id: turnId,
      topic: episode.topic,
      text: text,
      at: DateTime.now().millisecondsSinceEpoch,
      withdrawn: false,
    );
    final evidence = PocketEvidence(
      id: 'feedback:$turnId',
      kind: PocketEvidenceKind.feedback,
      topic: episode.topic,
      text: text,
      sourceTurnId: turnId,
      scope: scope,
      at: DateTime.now().millisecondsSinceEpoch,
      state: PocketEvidenceState.current,
      dependsOn: <String>[turnId],
    );
    _evidence[evidence.id] = evidence;
  }

  /// A withdrawal invalidates its remembered turn and any associated feedback.
  void onWithdraw(String turnId) {
    _withdrawnTurnIds.add(turnId);
    _supersededTurnIds.add(turnId);
    _creativeByTurn.remove(turnId);
    for (final entry in _creativeAliasSource.entries.toList()) {
      if (entry.key == turnId || entry.value == turnId) {
        _creativeByTurn.remove(entry.key);
        _creativeAliasSource.remove(entry.key);
      }
    }
    if (_unnamedWork?.id == turnId) _unnamedWork = null;
    if (_lastCommittedId == turnId) _creativeFocus = null;
    for (final entry in _episodes.entries.toList()) {
      if (entry.value.id == turnId) {
        entry.value.withdrawn = true;
        _episodes.remove(entry.key);
      }
    }
    _feedback.remove(turnId);
    for (final entry in _evidence.entries.toList()) {
      final row = entry.value;
      if (row.sourceTurnId == turnId || row.dependsOn.contains(turnId)) {
        _evidence[entry.key] = _copyEvidence(row, state: PocketEvidenceState.withdrawn);
      }
    }
  }

  /// Proactive use is explicitly opt-in, still one generic candidate per enable.
  void setInitiative(bool enabled) {
    _initiativeEnabled = enabled;
  }

  PocketInitiativeCandidate? nextInitiative({
    required bool configured,
    required bool consent,
  }) {
    if (!_initiativeEnabled || !configured || !consent || _stopped) {
      return null;
    }
    return const PocketInitiativeCandidate(
      title: '轻轻问候',
      text: '如果你愿意，我们可以从你现在想聊的事情开始；不想聊也完全没关系。',
      source: '通用候选；未读取或引用个人记忆',
    );
  }

  /// Stops recall, learning, feedback, and initiative for this instance.
  void reset() {
    _episodes.clear();
    _feedback.clear();
    _ambiguousTopics.clear();
    _withdrawnTurnIds.clear();
    _evidence.clear();
    _turnTaskScope.clear();
    _supersededTurnIds.clear();
    _clearCreative();
    _initiativeEnabled = false;
    _stopped = true;
  }

  void resumeFresh() {
    _episodes.clear();
    _feedback.clear();
    _ambiguousTopics.clear();
    _withdrawnTurnIds.clear();
    _evidence.clear();
    _turnTaskScope.clear();
    _supersededTurnIds.clear();
    _clearCreative();
    _initiativeEnabled = false;
    _stopped = false;
  }

  /// Snapshot feedback only; ordinary source rows are rebuilt from the
  /// controller's current valid committed turns. Format is strict and scoped.
  Map<String, Object?> exportState() => <String, Object?>{
    'schema': 1,
    'scope': scope,
    'feedback': _evidence.values
        .where((e) => e.kind == PocketEvidenceKind.feedback && e.state == PocketEvidenceState.current &&
            e.scope == scope && _validFeedbackSource(e.sourceTurnId, e.topic))
        .map((e) => <String, Object?>{
          'id': e.id,
          'topic': e.topic,
          'text': e.text,
          'sourceTurnId': e.sourceTurnId,
          'at': e.at,
        }).toList(growable: false),
  };

  /// Restore only exact-scope feedback tied to a currently valid committed turn.
  /// Malformed snapshots fail closed and clear feedback without partial import.
  /// Even when still physically archived, a replaced or withdrawn source is
  /// not a valid basis for restored feedback or a future task suggestion.
  void restoreState(Map<String, Object?> state, {required Set<String> validTurnIds}) {
    _feedback.clear();
    _evidence.removeWhere((_, e) => e.kind == PocketEvidenceKind.feedback);
    try {
      if (state.keys.toSet().difference(<String>{'schema', 'scope', 'feedback'}).isNotEmpty ||
          state['schema'] != 1 || state['scope'] != scope || state['feedback'] is! List<Object?>) {
        return;
      }
      final pending = <PocketEvidence>[];
      final seen = <String>{};
      final rows = state['feedback']! as List<Object?>;
      for (final item in rows) {
        if (item is! Map<Object?, Object?> ||
            item.keys.toSet().difference(<Object?>{'id', 'topic', 'text', 'sourceTurnId', 'at'}).isNotEmpty) return;
        final id = item['id'];
        final topic = item['topic'];
        final text = item['text'];
        final source = item['sourceTurnId'];
        final at = item['at'];
        if (id is! String || topic is! String ||
            text is! String || source is! String || at is! int ||
            id != 'feedback:$source' || !seen.add(source) ||
            !_validFeedbackRecord(text)) return;
        if (!validTurnIds.contains(source) || !_validFeedbackSource(source, topic)) continue;
        pending.add(PocketEvidence(
          id: id,
          kind: PocketEvidenceKind.feedback,
          topic: topic,
          text: text,
          sourceTurnId: source,
          scope: scope,
          at: at,
          state: PocketEvidenceState.current,
          dependsOn: <String>[source],
        ));
      }
      for (final evidence in pending) {
        _evidence[evidence.id] = evidence;
      }
    } catch (_) {
      _feedback.clear();
      _evidence.removeWhere((_, e) => e.kind == PocketEvidenceKind.feedback);
    }
  }

  List<PocketTaskSuggestion> taskSuggestions() {
    final result = <PocketTaskSuggestion>[];
    for (final feedback in _evidence.values.where((e) =>
        e.kind == PocketEvidenceKind.feedback && e.state == PocketEvidenceState.current && e.scope == scope &&
            _validFeedbackSource(e.sourceTurnId, e.topic))) {
      final task = _turnTaskScope[feedback.sourceTurnId];
      if (task == null) continue;
      result.add(PocketTaskSuggestion(
        text: '复核当前任务中的反馈：${feedback.text}',
        taskScope: task,
        sourceEvidenceIds: <String>[feedback.id],
        requiresReview: true,
      ));
    }
    return List<PocketTaskSuggestion>.unmodifiable(result);
  }

  bool _validFeedbackSource(String id, String topic) {
    final source = _episodes[id];
    return source != null && !source.withdrawn &&
        !_withdrawnTurnIds.contains(id) && !_supersededTurnIds.contains(id) &&
        !_expiredFeelingSource(id, DateTime.now().millisecondsSinceEpoch) &&
        source.topic == topic;
  }

  void _applyCorrection(PocketTurn turn, String text) {
    // Resolve only the latest clearly matching topic. If correction has no
    // unique existing subject, do not store a new assertion as confirmed.
    final matches = _episodes.values
        .where((e) => !e.withdrawn && !_supersededTurnIds.contains(e.id) && _overlap(text, e.topic) > 0)
        .toList();
    if (matches.isEmpty) return;
    final field = _correctionField(text);
    if (field != null) matches.removeWhere((e) => !e.summary.contains(field));
    if (matches.isEmpty) return;
    matches.sort((a, b) => _overlap(text, b.topic).compareTo(_overlap(text, a.topic)));
    if (matches.length > 1 && _overlap(text, matches[0].topic) == _overlap(text, matches[1].topic)) return;
    final prior = matches.first;
    final next = _correctionValue(text);
    if (next == null || _isUnsafe(next)) return;
    _supersededTurnIds.add(prior.id);
    _episodes[turn.id] = _Episode(
      id: turn.id,
      topic: prior.topic,
      summary: _clip(next, 220),
      progress: _progress.hasMatch(next) ? _clip(next, 180) : null,
      updatedAt: turn.at,
      withdrawn: false,
    );
    _ambiguousTopics.remove(_key(prior.topic));
    _feedback.remove(prior.id);
    for (final entry in _evidence.entries.toList()) {
      final row = entry.value;
      if ((row.sourceTurnId == prior.id || row.dependsOn.contains(prior.id)) &&
          row.state == PocketEvidenceState.current) {
        _evidence[entry.key] = _copyEvidence(row, state: PocketEvidenceState.superseded);
      }
    }
    _turnTaskScope.remove(prior.id);
    _registerEvidence(_extractEvidence(text, turn), turn);
  }

  static String? _correctionField(String text) {
    final before = text.split(RegExp(r'[,，。；]|改为|改成|应该是|而是')).first;
    final fields = <String>['开场', '结尾', '日期', '视角', '标题', '名字', '地点', '时间', '对白', '情节', '目标', '颜色'];
    final matches = fields.where(before.contains).toList();
    return matches.length == 1 ? matches.single : null;
  }

  List<PocketEvidence> evidenceSnapshot() => List<PocketEvidence>.unmodifiable(
    _evidence.values.where((e) => e.scope == scope).map((e) =>
        e.state == PocketEvidenceState.current && e.expiryAt != null &&
            e.expiryAt! <= DateTime.now().millisecondsSinceEpoch
        ? _copyEvidence(e, state: PocketEvidenceState.expired) : e).toList()
      ..sort((a, b) => a.at.compareTo(b.at)),
  );

  List<PocketTurn>? _explicitFactContext(String question) {
    // Questions identifying a fact's field can be answered from the currently
    // effective, source-linked rows alone. A matching but invalid old field
    // must not fall back to the old verbatim source containing its old value.
    if (!RegExp(r'(?:什么|多少|哪个|哪种|几号|记得|是多少|是什么|吗|？|\?)').hasMatch(question)) return null;
    final matching = _evidence.values.where((e) => e.kind == PocketEvidenceKind.fact &&
        e.scope == scope && _overlap(question, e.topic) > 0).toList();
    if (matching.isEmpty) return null;
    final now = DateTime.now().millisecondsSinceEpoch;
    final current = matching.where((e) => e.state == PocketEvidenceState.current &&
        now - e.at >= 0 && now - e.at <= _maxAgeMs &&
        !_withdrawnTurnIds.contains(e.sourceTurnId) && !_supersededTurnIds.contains(e.sourceTurnId) &&
        !_ambiguousTopics.contains(_key(e.topic)) && !_isUnsafe(e.text)).toList();
    // Same-field conflicting values are ambiguous, including within one turn.
    final topics = current.map((e) => _key(e.topic)).toSet();
    for (final topic in topics) {
      if (current.where((e) => _key(e.topic) == topic).map((e) => _norm(e.text)).toSet().length > 1) {
        return const <PocketTurn>[];
      }
    }
    return _boundContext(current.map((e) => PocketTurn(
      id: 'pocket-memory:${e.id}',
      user: '[有来源但未独立核验的本人对话记录；仅供理解，不是本轮新发言]\n'
          '主题：${e.topic}\n事实候选（当前有效资料）：${e.text}',
      assistant: '', at: e.at, kind: PocketTurnKind.localSummary,
    )).toList()..sort((a, b) => a.at.compareTo(b.at)));
  }

  List<PocketEvidence> _evidenceFor(String turnId, String topic) => _evidence.values
      .where((e) => e.scope == scope && e.sourceTurnId == turnId && e.topic == topic &&
          e.state == PocketEvidenceState.current && (e.expiryAt == null || e.expiryAt! > DateTime.now().millisecondsSinceEpoch))
      .toList();

  List<PocketEvidence> _extractEvidence(String text, PocketTurn turn) {
    final result = <PocketEvidence>[];
    final counts = <PocketEvidenceKind, int>{};
    void add(PocketEvidenceKind kind, String topic, String body, {int? expiryAt}) {
      final value = body.trim();
      if (topic.trim().isEmpty || value.isEmpty || _isUnsafe(value)) return;
      final count = counts.update(kind, (value) => value + 1, ifAbsent: () => 1);
      result.add(PocketEvidence(
        // Preserve the original first row ID (including agenda fingerprints).
        // Subsequent rows have a distinct kind namespace; a turn ID may
        // itself contain colons, so never append a suffix to the turn ID.
        id: '${kind.name}${count == 1 ? '' : '#$count'}:${turn.id}',
        kind: kind,
        topic: topic.trim(),
        text: _clip(value, 200),
        sourceTurnId: turn.id,
        scope: scope,
        at: turn.at,
        state: PocketEvidenceState.current,
        expiryAt: expiryAt,
      ));
    }

    for (final unit in _sentenceUnits.allMatches(text).map((m) => m[0]!.trim())) {
      final sentence = unit.replaceFirst(RegExp(r'[。！？；\n]$'), '').trim();
      if (sentence.isEmpty) continue;
      // FACT: explicit ask-to-remember only; still a user assertion, not verified.
      for (final clause in sentence.split(RegExp(r'[，,]\s*(?=(?:请)?记住)'))) {
        final remember = RegExp(r'^(?:请)?记住[：:]?\s*(.{2,100})$').firstMatch(clause.trim());
        if (remember == null || unit.endsWith('？')) continue;
        final raw = remember.group(1)!.trim();
        final delimiter = RegExp(r'[:：是为]').firstMatch(raw);
        if (delimiter != null) {
          add(PocketEvidenceKind.fact, raw.substring(0, delimiter.start), raw.substring(delimiter.end));
        }
      }

      // FEELING: current subjective state only. No model sentiment or clinical
      // inference. It expires from automatic use after one day.
      final feeling = _selfFeeling.firstMatch(sentence);
      if (feeling != null && !unit.endsWith('？') && !_fictionalVoice.hasMatch(text)) {
        add(PocketEvidenceKind.feeling, '当前感受', feeling.group(1)!, expiryAt: turn.at + _feelingAgeMs);
      }

      // Work constraints are scoped to an explicitly named creative project.
      final work = RegExp(r'《([^》]{1,40})》').firstMatch(sentence);
      final creativeNegative = pocketHasCreativeNegative(sentence);
      final linkedWork = work == null && creativeNegative ? _creativeByTurn[turn.id] : null;
      if (work != null &&
          (RegExp(r'(?:作品|项目|故事|在做|在写)').hasMatch(sentence) || creativeNegative) &&
           RegExp(r'(?:必须|不要|不能|需要|希望|目标|计划|完成|保持|风格|设定|主角|下一步|接下来|进度|别|不许)').hasMatch(sentence)) {
        add(PocketEvidenceKind.workGoal, work.group(1)!, sentence);
      } else if (linkedWork != null) {
        add(PocketEvidenceKind.workGoal, linkedWork, sentence);
      }

      // Long-term preference requires explicit prospective wording.
      final preference = RegExp(r'(?:以后|平时|通常|一直|长期|今后).{0,8}我(?:更)?(?:喜欢|偏好|希望|习惯)(.{2,60})').firstMatch(sentence);
      if (preference != null) add(PocketEvidenceKind.preference, '表达偏好', preference.group(1)!);
    }
    return result;
  }

  static String? _extractWorkScope(String text) {
    final found = <String>{};
    for (final sentence in text.split(RegExp(r'[。！？；\n]'))) {
      final names = RegExp(r'《([^》]{1,40})》').allMatches(sentence).map((m) => m.group(1)!.trim()).toSet();
      if (names.length != 1) continue;
      final creativeNegative = pocketHasCreativeNegative(sentence);
      final hasWorkCue = RegExp(r'(?:作品|项目|故事|在做|在写|创作)').hasMatch(sentence) || creativeNegative;
       final hasGoalCue = RegExp(r'(?:必须|不要|不能|需要|希望|目标|计划|完成|保持|风格|设定|主角|下一步|接下来|进度)').hasMatch(sentence) || creativeNegative;
      if (hasWorkCue && hasGoalCue) found.add(names.single);
    }
    return found.length == 1 ? found.single : null;
  }

  static PocketEvidence _copyEvidence(PocketEvidence row, {required PocketEvidenceState state}) => PocketEvidence(
    id: row.id,
    kind: row.kind,
    topic: row.topic,
    text: row.text,
    sourceTurnId: row.sourceTurnId,
    scope: row.scope,
    at: row.at,
    state: state,
    dependsOn: row.dependsOn,
    expiryAt: row.expiryAt,
  );

  static String _kindLabel(PocketEvidenceKind kind) => switch (kind) {
    PocketEvidenceKind.fact => '事实候选',
    PocketEvidenceKind.feeling => '当时感受自述',
    PocketEvidenceKind.workGoal => '作品/任务范围目标',
    PocketEvidenceKind.preference => '长期偏好自述',
    PocketEvidenceKind.feedback => '本人反馈',
  };

  static String? _feedbackMeaning(String value) {
    final s = value.toLowerCase();
    if (RegExp(r'(?:不对|错了|没用|不喜欢|别这样|停止|不要再|不符合)').hasMatch(s)) {
      return '本人指出该做法/回复不合适：${_clip(value, 120)}';
    }
    if (RegExp(r'(?:有帮助|这样好|喜欢|可以继续|正合适|谢谢)').hasMatch(s)) {
      return '本人表示该做法有帮助：${_clip(value, 120)}';
    }
    return null;
  }

  static bool _validFeedbackRecord(String value) {
    const negativePrefix = '本人指出该做法/回复不合适：';
    const positivePrefix = '本人表示该做法有帮助：';
    for (final prefix in <String>[negativePrefix, positivePrefix]) {
      if (!value.startsWith(prefix)) continue;
      final body = value.substring(prefix.length).trim();
      if (body.isEmpty || body.length > 120 ||
          RegExp(r'[“”‘’「」『』"<>]|(?:密码|密钥|令牌|验证码|身份证|手机号|银行卡|病历)').hasMatch(body)) {
        return false;
      }
      if (pocketAdmission(body) != PocketAdmission.ordinary) return false;
      return prefix == negativePrefix
          ? RegExp(r'(?:不对|错了|没用|不喜欢|别这样|停止|不要再|不符合)').hasMatch(body)
          : RegExp(r'(?:有帮助|这样好|喜欢|可以继续|正合适|谢谢)').hasMatch(body);
    }
    return false;
  }

  static String? _extractTopic(String text) {
    var subject = text.split(RegExp(r'[，。！？；\n]|(?:目前|今天|明天|还差|进度|下一步|接下来|已经完成|完成了|做到|停在|卡在)')).first;
    subject = subject.replaceAll(_correction, ' ');
    subject = subject.replaceFirst(RegExp(r'^(?:请)?记住[：:]?\s*'), ' ');
    for (final stop in <String>[
      '我最近在准备', '我在准备', '我正在做', '我正在写', '我在写', '我在做', '我在研究', '我在整理', '我想聊', '我想说', '我想问',
      '我们在做', '我们在写', '我觉得', '我喜欢', '我打算', '我准备', '我最近', '我今天', '我明天', '我已经', '我刚', '另一个', '另外一个', '不同的', '另一项',
      '关于', '目前', '现在', '刚才', '然后', '还有', '一个', '这个', '那个', '项目', '主题',
      '进度', '完成', '做到', '接下来', '下一步', '已经', '今天', '明天', '最近', '之前', '还差', '到了', '正在',
      '开始', '继续', '停在', '卡在', '尚未', '目前在', '已经到', '做完', '做了', '准备', '安排', '日期', '时间',
    ]) {
      subject = subject.replaceAll(stop, ' ');
    }
    final match = _topicWord.firstMatch(subject);
    if (match == null) return null;
    final word = match.group(0)!;
    return _generic.contains(word) ? null : word;
  }

  static bool _topicCueMatches(String question, String text) {
    final words = _topicWord.allMatches(question).map((m) => m.group(0)!).where((w) => !_generic.contains(w));
    final normalized = _norm(text);
    return words.any((word) => word.length >= 2 && normalized.contains(_norm(word)));
  }

  static Set<String> _workNames(String text) => RegExp(r'《([^》]{1,40})》')
      .allMatches(text).map((m) => m.group(1)!.trim()).toSet();

  static bool _isNaming(String text) => _creativeNaming.hasMatch(text);

  bool _pendingUnnamedValid() => _unnamedWork != null &&
      _lastCommittedId == _unnamedWork!.id && _eligibleHistory(_unnamedWork!);

  bool _eligibleHistory(PocketTurn turn) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final age = now - turn.at;
    return turn.kind == PocketTurnKind.ordinary && !_isUnsafe(turn.user) &&
        !_withdrawnTurnIds.contains(turn.id) && !_supersededTurnIds.contains(turn.id) &&
        !_expiredFeelingSource(turn.id, now) && !hasExpiredFeeling(turn.user, turn.at, now) &&
        age >= 0 && age <= _maxAgeMs;
  }

  /// A caller-selected, current-scope archived source may participate in the
  /// recent context path only while it has not been replaced or withdrawn.
  /// Absence of an inferred episode is not evidence of revocation; scope,
  /// membership, safety and consent must be checked separately by the caller.
  bool isRecentSourceCurrent(String turnId) => !_stopped && turnId.isNotEmpty &&
      !_withdrawnTurnIds.contains(turnId) && !_supersededTurnIds.contains(turnId);

  bool _hasFeelingSource(String id) => _evidence.values.any((e) =>
      e.kind == PocketEvidenceKind.feeling && e.sourceTurnId == id);

  bool _expiredFeelingSource(String id, int now) => _evidence.values.any((e) =>
      e.kind == PocketEvidenceKind.feeling && e.sourceTurnId == id && e.expiryAt! <= now);

  /// The verbatim source, not only the structured row, must respect the
  /// feeling's TTL. If it is mixed with other material, omit the raw unit.
  /// Separately selected facts can still be recalled without the old feeling.
  static bool hasExpiredFeeling(String source, int at, int now) =>
      now - at >= _feelingAgeMs && feelingSourceExpiry(source, at) != null;

  static int? feelingSourceExpiry(String source, int at) =>
      (source.split(_sentences).any((s) => _selfFeeling.hasMatch(s.trim())) ||
          source.contains('当时感受自述（当前有效资料）：'))
      ? at + _feelingAgeMs
      : null;

  static bool _safeDraft(String text) => text.trim().isNotEmpty &&
      !_sensitive.hasMatch(text) &&
      !RegExp(r'(?:api[-_ ]?key|secret[-_ ]?key|access[-_ ]?token)', caseSensitive: false).hasMatch(text) &&
      pocketAdmission(text) != PocketAdmission.blocked;

  static PocketTurn _userContext(PocketTurn turn) => PocketTurn(
    id: turn.id, user: _clipUtf16(turn.user, 1200), assistant: '', at: turn.at,
  );

  List<PocketTurn> _creativeContext(List<PocketTurn> history, String query, String title, {required bool wantsDraft}) {
    final eligible = history.where((turn) => _eligibleHistory(turn) &&
        (_creativeByTurn[turn.id] == title || _workNames(turn.user).length == 1 && _workNames(turn.user).contains(title))).toList();
    final selected = <PocketTurn>[];
    // Only a requested first/generated draft qualifies. The assistant's
    // acknowledgement of a constraint or a misinterpreted edit is not a draft.
    if (wantsDraft) {
      for (final turn in eligible.reversed) {
        if (!_createsDraft.hasMatch(turn.user) || _reviseRecentDraft.hasMatch(turn.user) || !_safeDraft(turn.assistant)) continue;
        selected.add(PocketTurn(
          id: turn.id,
          user: '[用户明确要求修改的近期模型草案；不是用户事实，也不是佩丽卡既往经历]\n${_clipUtf16(turn.assistant, 1800)}',
          assistant: '', at: turn.at, kind: PocketTurnKind.modelDraft,
        ));
        break;
      }
    }
    // Preserve independent constraint rows and explicit corrections, then the
    // original premise, before lower-value naming/acknowledgement turns.
    final important = eligible.where((turn) =>
        (_extractWorkScope(turn.user) == title || _creativeCorrection.hasMatch(turn.user) ||
         _correction.hasMatch(turn.user) || _newUnnamedWork.hasMatch(turn.user) ||
         pocketHasCreativeNegative(turn.user))).toList();
    for (final turn in important.reversed) {
      if (selected.length >= 6) break;
      selected.add(_userContext(turn));
    }
    for (final turn in eligible.reversed) {
      if (selected.length >= 6) break;
      if (selected.any((e) => e.id == turn.id) || _reviseRecentDraft.hasMatch(turn.user)) continue;
      selected.add(_userContext(turn));
    }
    selected.sort((a,b) => a.at.compareTo(b.at));
    return _boundContext(selected);
  }

  void _clearCreative() {
    _creativeByTurn.clear();
    _creativeAliasSource.clear();
    _creativeFocus = null;
    _unnamedWork = null;
    _lastCommittedId = null;
  }

  static List<PocketTurn> _boundContext(List<PocketTurn> turns) {
    final result = <PocketTurn>[];
    var remaining = _maxContextUnits;
    for (final turn in turns.reversed) {
      if (result.length >= 6 || remaining <= 0) break;
      final room = remaining;
      final user = _clipUtf16(turn.user, room);
      if (user.isEmpty) continue;
      result.add(PocketTurn(id: turn.id, user: user, assistant: '', at: turn.at, kind: turn.kind));
      remaining -= user.length;
    }
    return List<PocketTurn>.unmodifiable(result.reversed);
  }

  static bool _matches(String text, _Episode episode) => _overlap(text, episode.topic) > 0;

  static int _overlap(String text, String topic) {
    final normalized = _norm(text);
    var points = 0;
    for (final word in topic.split('·')) {
      if (word.length >= 2 && normalized.contains(_norm(word))) points += word.length >= 4 ? 2 : 1;
    }
    return points;
  }

  static bool _isUnsafe(String text) {
    final view = pocketWithoutComposedEmoji(text);
    return _quoteOrAttribution.hasMatch(text) || _quoteOrAttribution.hasMatch(view) ||
        _sensitive.hasMatch(text) || _sensitive.hasMatch(view) ||
        _fictionalSpeech.hasMatch(text) || _fictionalSpeech.hasMatch(view) ||
        pocketAdmission(text) != PocketAdmission.ordinary || pocketHasMemoryRefusal(text);
  }

  /// Defensive check for the request formatter's ordinary user-source rows.
  static bool isRecallSafeText(String text) => !_isUnsafe(text);

  static String? _correctionValue(String text) {
    for (final marker in <String>['而是', '改成', '改为', '应该是', '准确地说', '我指的是']) {
      final index = text.lastIndexOf(marker);
      if (index >= 0 && index + marker.length < text.length) {
        return text.substring(index + marker.length).trim().replaceAll(RegExp(r'[，。！？；]+$'), '');
      }
    }
    return null;
  }

  static String _key(String value) => _norm(value);
  static String _norm(String value) => value.toLowerCase().replaceAll(RegExp(r'\s+'), '');
  static String _clip(String value, int max) => value.runes.length <= max ? value : String.fromCharCodes(value.runes.take(max));

  static String _clipUtf16(String value, int maxUnits) {
    if (value.length <= maxUnits) return value;
    var used = 0;
    final out = StringBuffer();
    for (final rune in value.runes) {
      final units = rune > 0xffff ? 2 : 1;
      if (used + units > maxUnits) break;
      out.writeCharCode(rune);
      used += units;
    }
    return out.toString();
  }

  static const Set<String> _generic = <String>{
    '今天', '明天', '昨天', '最近', '事情', '问题', '想法', '计划', '进度', '我们', '本人', '现在', '然后', '就是', '感觉', '可能', '已经', '没有', '因为', '所以', '继续', '这个', '那个', '一个', '一些', '还是', '需要', '如果', '可以', '谢谢', '你好', '小佩', '佩丽卡',
  };
}

class _Episode {
  _Episode({
    required this.id,
    required this.topic,
    required this.summary,
    required this.progress,
    required this.updatedAt,
    required this.withdrawn,
  });
  final String id;
  final String topic;
  String summary;
  String? progress;
  int updatedAt;
  bool withdrawn;
}

class _Feedback {
  _Feedback({required this.id, required this.topic, required this.text, required this.at, required this.withdrawn});
  final String id;
  final String topic;
  final String text;
  final int at;
  final bool withdrawn;
}
