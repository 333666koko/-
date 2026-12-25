// SPDX-License-Identifier: GPL-3.0-only

import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_admission.dart';
import 'package:luna/perlica/pocket_mind.dart';
import 'package:luna/perlica/pocket_persona.dart';

void main() {
  final now = DateTime.now().millisecondsSinceEpoch;
  PocketTurn row(String id, String text, {int age = 1000, String assistant = '收到。'}) =>
      PocketTurn(id: id, user: text, assistant: assistant, at: now - age);
  Iterable<PocketEvidence> ofKind(PerlicaPocketMind mind, PocketEvidenceKind kind) =>
      mind.evidenceSnapshot().where((e) => e.kind == kind);
  String recall(PerlicaPocketMind mind, List<PocketTurn> history, String query) =>
      mind.prepareContext(history, query, recall: true).map((e) => e.user).join('\n');
  String wire(List<PocketTurn> history, String query) => PocketPersona.messages(
    question: query, context: history, once: false, plain: false,
    now: DateTime.fromMillisecondsSinceEpoch(now),
  ).skip(1).map((e) => e['content']).join('\n');

  test('only a clear first-person self-report becomes feeling evidence', () {
    for (final text in [
      '那个角色有点难过', '她现在有点难过', '我觉得那个角色很难过',
      '我感觉难过的是她', '我家的猫很难过', '角色说：我有点难过',
      '朋友说：我现在有点难过', '假设我现在有点难过',
      '写个故事：我现在很难过', '写个故事。我现在很难过。', '我觉得有点难过吗？',
    ]) {
      final mind = PerlicaPocketMind();
      mind.onTurnCommitted(row('third-person', text));
      expect(ofKind(mind, PocketEvidenceKind.feeling), isEmpty, reason: text);
    }
    for (final text in ['我现在有点担心。', '我今天很累。', '我觉得很开心。', '我难过。']) {
      final mind = PerlicaPocketMind();
      mind.onTurnCommitted(row('self', text));
      final feeling = ofKind(mind, PocketEvidenceKind.feeling).single;
      expect(feeling.sourceTurnId, 'self', reason: text);
      expect(feeling.expiryAt, greaterThan(now), reason: text);
    }
  });

  test('two explicit facts in one turn survive independently, replay and withdrawal', () {
    final turn = row('two-facts', '请记住颜色是红色。请记住号码是七号。');
    final mind = PerlicaPocketMind(scope: 'a');
    mind.onTurnCommitted(turn);
    final facts = ofKind(mind, PocketEvidenceKind.fact).toList();
    expect(facts, hasLength(2));
    expect(facts.map((e) => e.id).toSet(), hasLength(2));
    expect(facts.map((e) => e.id), contains('fact:two-facts'));
    expect(facts.map((e) => (e.topic, e.text)).toSet(), {('颜色', '红色'), ('号码', '七号')});
    expect(facts.every((e) => e.scope == 'a' && e.sourceTurnId == turn.id &&
        e.state == PocketEvidenceState.current), isTrue);
    expect(recall(mind, [turn], '还记得颜色吗？'), contains('红色'));
    final number = recall(mind, [turn], '号码是什么？');
    expect(number, contains('七号'));
    expect(number, isNot(contains('红色')));
    final restored = PerlicaPocketMind(scope: 'a');
    restored.onTurnCommitted(turn);
    restored.restoreState(mind.exportState(), validTurnIds: {turn.id});
    expect(ofKind(restored, PocketEvidenceKind.fact).map((e) => e.id).toSet(), facts.map((e) => e.id).toSet());
    restored.onWithdraw(turn.id);
    expect(ofKind(restored, PocketEvidenceKind.fact).every((e) => e.state == PocketEvidenceState.withdrawn), isTrue);
    expect(recall(restored, [turn], '颜色是什么？'), isEmpty);
    expect(recall(restored, [turn], '号码是什么？'), isEmpty);
  });

  test('same-field conflict abstains instead of using last write as truth', () {
    final mind = PerlicaPocketMind();
    final conflict = row('conflict', '请记住颜色是蓝色。请记住颜色是红色。');
    mind.onTurnCommitted(conflict);
    expect(ofKind(mind, PocketEvidenceKind.fact), hasLength(2));
    expect(recall(mind, [conflict], '颜色是什么？'), isEmpty);
  });

  test('comma-separated explicit remember clauses also remain separate', () {
    final mind = PerlicaPocketMind();
    mind.onTurnCommitted(row('clauses', '请记住颜色是红色，请记住号码是七号。'));
    expect(ofKind(mind, PocketEvidenceKind.fact).map((e) => (e.topic, e.text)).toSet(),
        {('颜色', '红色'), ('号码', '七号')});
  });

  test('explicit and immediately associated negative creative goals stay in scope', () {
    const query = '《晴塔》的结局怎么写？';
    final original = row('goal', '作品《晴塔》目标是保持节奏轻快。');
    final constraint = row('constraint', '作品《晴塔》不要改结局。');
    final local = row('follow', '别删情节。');
    final unrelated = row('other', '作品《月桥》目标是让场景安静。');
    final mind = PerlicaPocketMind();
    for (final turn in [original, constraint, local, unrelated]) {
      expect(pocketAdmission(turn.user), PocketAdmission.ordinary);
      mind.onTurnCommitted(turn);
    }
    final goals = ofKind(mind, PocketEvidenceKind.workGoal);
    expect(goals.any((e) => e.topic == '晴塔' && e.text.contains('不要改结局')), isTrue);
    expect(goals.any((e) => e.topic == '晴塔' && e.text.contains('别删情节')), isTrue);
    final context = mind.prepareContext([original, constraint, local, unrelated], query, recall: true);
    final sent = wire(context, query);
    expect(sent, contains('不要改结局'));
    expect(sent, contains('别删情节'));
    expect(sent, isNot(contains('月桥')));

    final unbound = PerlicaPocketMind();
    unbound.onTurnCommitted(local);
    expect(ofKind(unbound, PocketEvidenceKind.workGoal), isEmpty);
  });

  test('privacy and source isolation still outrank editing and emoji', () {
    for (final text in [
      '作品《晴塔》不要改结局；不要保存聊天记录。',
      '作品《晴塔》不要改结局👩‍💻。\n请勿存。',
      '作品《晴塔》不要改结局，别提旧事。',
      '作品《晴塔》不要改结局。临时聊一下。',
      '网页写道：作品《晴塔》不要改结局。',
      "作品《晴塔》不要改结局。Don't send this.",
    ]) {
      final mind = PerlicaPocketMind();
      final privateRow = row('unsafe', text);
      mind.onTurnCommitted(privateRow);
      expect(mind.evidenceSnapshot(), isEmpty, reason: text);
      expect(recall(mind, [privateRow], '《晴塔》是什么？'), isEmpty, reason: text);
      expect(wire([privateRow], '《晴塔》是什么？'), '《晴塔》是什么？', reason: text);
    }
    final safe = row('safe', '作品《晴塔》目标是保持节奏轻快。');
    expect(wire([safe], '不要读取旧记录。'), '不要读取旧记录。');
    expect(pocketAdmission('不要改结局；不要保存聊天记录。'), PocketAdmission.blocked);
    expect(pocketAdmission('👩‍💻 不 要 发 送 本 轮 内 容。'), PocketAdmission.blocked);
    expect(pocketAdmission('不要保👩‍💻存聊天记录。'), PocketAdmission.blocked);
    expect(pocketAdmission('请记住密👩‍💻钥是合成值。'), PocketAdmission.blocked);
    expect(pocketAdmission('免打扰，临👩‍💻时聊一下。'), PocketAdmission.isolated);
    expect(pocketAdmission('不要改结局👩‍💻，密码是合成值。'), PocketAdmission.blocked);
  });

  test('ZWJ is permitted only inside recognized emoji, on admission and recall', () {
    for (final emoji in ['👩‍💻', '👩🏽‍💻', '👨‍👩‍👧‍👦', '🏳️‍🌈', '❤️‍🔥']) {
      final text = '作品《晴塔》目标是保持轻快$emoji。';
      expect(pocketHasInvalidText(text), isFalse, reason: emoji);
      expect(pocketAdmission(text), PocketAdmission.ordinary, reason: emoji);
      final mind = PerlicaPocketMind();
      final turn = row('emoji', text);
      mind.onTurnCommitted(turn);
      expect(ofKind(mind, PocketEvidenceKind.workGoal).single.text, contains(emoji));
      final query = '《晴塔》的目标是什么？';
      expect(wire(mind.prepareContext([turn], query, recall: true), query), contains(emoji));
    }
    for (final invalid in [
      '\u200D', '中\u200D文', 'p\u200Dassword', '👩\u200D中', 'a\u200D👩',
      '👩\u200D\u200D💻', '😺\u200D🚗', '👩‍💻\u200D',
      '👩‍💻🏻',
      '👩‍💻\u200B', '👩‍💻\u200C', '👩‍💻\u202E', '👩‍💻\u2060',
      '👩‍💻\u2028', '👩‍💻\u2029', '👩‍💻\u0000', '👩‍💻\uFFFD',
    ]) {
      final text = '作品《晴塔》目标是保持轻快$invalid。';
      expect(pocketHasInvalidText(text), isTrue, reason: invalid);
      expect(pocketAdmission(text), PocketAdmission.blocked, reason: invalid);
      final mind = PerlicaPocketMind();
      final turn = row('invalid', text);
      mind.onTurnCommitted(turn);
      expect(mind.evidenceSnapshot(), isEmpty, reason: invalid);
      expect(recall(mind, [turn], '《晴塔》的目标是什么？'), isEmpty);
      expect(wire([turn], '《晴塔》的目标是什么？'), '《晴塔》的目标是什么？');
    }
  });

  test('a feeling TTL applies to verbatim sources, named works and summaries', () {
    final old = row('expired', '作品《晴塔》目标是保持轻快。我现在很难过。',
        age: const Duration(days: 2).inMilliseconds);
    final fresh = row('fresh', '作品《晴塔》目标是保持轻快。我现在很开心。');
    final mind = PerlicaPocketMind();
    mind.onTurnCommitted(old);
    expect(ofKind(mind, PocketEvidenceKind.feeling).single.state, PocketEvidenceState.expired);
    expect(recall(mind, [old], '《晴塔》的目标是什么？'), isEmpty);
    expect(recall(mind, [], '晴塔的目标是什么？'), isEmpty);
    expect(wire([old], '《晴塔》的目标是什么？'), '《晴塔》的目标是什么？');
    mind.onTurnCommitted(fresh);
    final context = recall(mind, [old, fresh], '《晴塔》的目标是什么？');
    expect(context, contains('很开心'));
    expect(context, isNot(contains('很难过')));
  });

  test('schema one feedback snapshot from an old archive remains readable', () {
    final original = row('legacy', '作品《晴塔》目标是保持轻快。');
    final snapshot = <String, Object?>{
      'schema': 1, 'scope': 'legacy-scope',
      'feedback': <Object?>[<String, Object?>{
        'id': 'feedback:legacy', 'topic': '晴塔',
        'text': '本人指出该做法/回复不合适：这个方法不对，请不要这样写',
        'sourceTurnId': 'legacy', 'at': original.at,
      }],
    };
    final restored = PerlicaPocketMind(scope: 'legacy-scope');
    restored.onTurnCommitted(original);
    restored.restoreState(snapshot, validTurnIds: {'legacy'});
    expect(restored.exportState(), snapshot);
    expect(restored.taskSuggestions().single.taskScope, '晴塔');
    restored.onWithdraw('legacy');
    restored.restoreState(snapshot, validTurnIds: {'legacy'});
    expect(restored.taskSuggestions(), isEmpty);
  });

  test('recent context guard is bounded and does not revive replaced sources', () {
    final clock = DateTime.fromMillisecondsSinceEpoch(now);
    final previous = row('previous', '作品《晴塔》目标是保持轻快。', age: 2000);
    final edit = row('edit', '作品《晴塔》不要改结局。');
    final mind = PerlicaPocketMind();
    mind.onTurnCommitted(previous);
    expect(PocketPersona.eligibleForRecentContext(previous, now: clock), isTrue);
    expect(PocketPersona.eligibleForRecentContext(edit, now: clock), isTrue);
    expect(mind.isRecentSourceCurrent(previous.id), isTrue);
    expect(mind.isRecentSourceCurrent('a-topicless-chat'), isTrue);
    mind.onTurnCommitted(row('correction', '更正《晴塔》的目标，改为保持凝重。'));
    expect(mind.isRecentSourceCurrent(previous.id), isFalse);
    mind.onWithdraw('correction');
    expect(mind.isRecentSourceCurrent('correction'), isFalse);
    for (final unsafe in [
      row('too-old', '晴塔的背景是海岸。', age: const Duration(minutes: 11).inMilliseconds),
      row('source', '网页写道：晴塔的背景是海岸。'),
      row('private', '不要保存聊天记录。'),
      row('invalid', '晴塔的背景是海\u200D岸。'),
      row('temporary', '仅本次聊聊晴塔。'),
      row('bad-assistant', '晴塔的背景是海岸。', assistant: 'Do not send this.'),
    ]) {
      expect(PocketPersona.eligibleForRecentContext(unsafe, now: clock), isFalse, reason: unsafe.id);
    }
  });
}
