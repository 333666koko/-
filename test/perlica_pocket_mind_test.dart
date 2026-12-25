import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_mind.dart';

void main() {
  group('PerlicaPocketMind', () {
    final now = DateTime.now().millisecondsSinceEpoch;
    test('recall is opt-in and context preserves user-only committed turns', () {
      final mind = PerlicaPocketMind();
      final story = PocketTurn(
        id: 'a1',
        user: '我在写月港故事，主角刚找到旧灯塔。',
        assistant: '我们让她先听见潮声吧。',
        at: now - 86400000,
      );
      mind.onTurnCommitted(story);
      final current = <PocketTurn>[
        PocketTurn(id: 'a2', user: '继续月港故事，写到哪了？', assistant: '', at: now),
      ];

      expect(mind.prepareContext(current, current.single.user, recall: false), isEmpty);
      final withMemory = mind.prepareContext(current, current.single.user, recall: true);
      expect(withMemory.length, 2);
      expect(withMemory.last.user, contains('有来源但未独立核验'));
      expect(withMemory.last.user, contains('月港'));
      expect(withMemory.last.assistant, isEmpty);
      expect(withMemory.first.user, contains('继续月港故事'));
      expect(withMemory.first.assistant, isEmpty);
      expect(withMemory.any((turn) => turn.user.contains('我们让她先听见潮声')), isFalse);
    });

    test('no topic cue, quoted text, hearsay, and sensitive material are not recalled or stored', () {
      final mind = PerlicaPocketMind();
      final refused = <PocketTurn>[];
      for (final (id, text) in <(String, String)>[
        ('greet', '你好，今天怎么样？'),
        ('quote', '「我在学做木船」只是示例。'),
        ('hearsay', '朋友说我在学做木船。'),
        ('secret', '我在学做木船，密码是abc123。'),
        ('refuse', '这次只是临时聊天，不保存。'),
      ]) {
        final turn = PocketTurn(id: id, user: text, assistant: '记住了', at: now - 1000);
        mind.onTurnCommitted(turn);
        refused.add(turn);
      }
      final valid = PocketTurn(id: 'valid', user: '我在做木船，木船外壳已打磨完成。', assistant: '可以试着上色。', at: now);
      const query = '木船外壳已打磨完成了吗？';
      expect(mind.prepareContext(refused, query, recall: true), isEmpty);
      mind.onTurnCommitted(valid);
      final context = mind.prepareContext(<PocketTurn>[...refused, valid], query, recall: true);
      expect(context, isNotEmpty);
      final body = context.map((turn) => turn.user).join('\n');
      expect(body, contains('木船外壳已打磨完成'));
      expect(body, isNot(contains('密码')));
      expect(body, isNot(contains('朋友说')));
      expect(body, isNot(contains('只是示例')));
      expect(context.every((turn) => turn.assistant.isEmpty), isTrue);
    });

    test('expired and future-dated topic records do not enter either recall path', () {
      final mind = PerlicaPocketMind();
      final history = <PocketTurn>[
        PocketTurn(id: 'expired', user: '我在做月港故事，已经完成古桥地图。', assistant: '', at: now - const Duration(days: 31).inMilliseconds),
        PocketTurn(id: 'future', user: '我在做月港故事，已经完成海港地图。', assistant: '', at: now + const Duration(days: 1).inMilliseconds),
      ];
      for (final row in history) {
        mind.onTurnCommitted(row);
      }
      expect(mind.prepareContext(history, '月港故事目前完成地图了吗？', recall: true), isEmpty);
    });

    test('cross-day topic progress follows an explicit topic, but conflicting names abstain', () {
      final mind = PerlicaPocketMind();
      mind.onTurnCommitted(PocketTurn(
        id: 'p1',
        user: '我在做星桥计划，目前完成草图。',
        assistant: '听起来不错。',
        at: now - 172800000,
      ));
      mind.onTurnCommitted(PocketTurn(
        id: 'p2',
        user: '星桥计划今天还差校对，明天继续。',
        assistant: '好呀。',
        at: now - 86400000,
      ));
      final recalled = mind.prepareContext(
        const [],
        '我们接着聊星桥计划，进度到哪？',
        recall: true,
      );
      expect(recalled, hasLength(1));
      expect(recalled.single.user, contains('明天继续'));

      mind.onTurnCommitted(PocketTurn(
        id: 'p3',
        user: '我另一个星桥计划刚开始做预算。',
        assistant: '好的。',
        at: now,
      ));
      // Matching ambiguity must not select the newest same-name project.
      expect(
        mind.prepareContext(const [], '星桥计划进度如何？', recall: true),
        isEmpty,
      );
    });

    test('a clear correction supersedes the old value and withdrawal removes it', () {
      final mind = PerlicaPocketMind();
      mind.onTurnCommitted(PocketTurn(
        id: 'c1',
        user: '我在准备北窗展览，日期是五月。',
        assistant: '收到。',
        at: now - 1000,
      ));
      mind.onTurnCommitted(PocketTurn(
        id: 'c2',
        user: '更正北窗展览的日期，应该是六月。',
        assistant: '谢谢你纠正我。',
        at: now,
      ));
      final history = <PocketTurn>[
        PocketTurn(id: 'c1', user: '我在准备北窗展览，日期是五月。', assistant: '收到。', at: now - 1000),
        PocketTurn(id: 'c2', user: '更正北窗展览的日期，应该是六月。', assistant: '谢谢你纠正我。', at: now),
      ];
      final corrected = mind.prepareContext(history, '北窗展览日期是什么？', recall: true);
      expect(corrected, isNotEmpty);
      final correctedText = corrected.map((turn) => turn.user).join('\n');
      expect(correctedText, contains('六月'));
      expect(correctedText, isNot(contains('五月')));

      mind.onWithdraw('c2');
      expect(mind.prepareContext(history, '北窗展览日期是什么？', recall: true), isEmpty);
    });

    test('feedback is qualitative, linked to its turn, and withdrawable', () {
      final mind = PerlicaPocketMind();
      mind.onTurnCommitted(PocketTurn(
        id: 'f1',
        user: '我在研究青瓷釉色，进度刚到配方对照。',
        assistant: '可以先列出变量。',
        at: now,
      ));
      mind.onFeedback('f1', '这个方法不对，别这样继续');
      var context = mind.prepareContext(const [], '青瓷釉色进度如何？', recall: true);
      expect(context.single.user, contains('本人指出该做法'));
      expect(context.single.user, isNot(contains('评分')));

      mind.onWithdraw('f1');
      context = mind.prepareContext(const [], '青瓷釉色进度如何？', recall: true);
      expect(context, isEmpty);
    });

    test('typed evidence distinguishes source, work scope, feeling and future preference', () {
      final mind = PerlicaPocketMind(scope: 'private-character-epoch-7');
      mind.onTurnCommitted(PocketTurn(
        id: 'typed-1',
        user: '请记住：我家猫的名字是小灰。我现在有点担心。作品《月港》目标是保持主角谨慎。以后我更喜欢简洁一点的回答。',
        assistant: '我会记住。',
        at: now,
      ));
      final rows = mind.evidenceSnapshot();
      expect(rows.map((row) => row.kind).toSet(), containsAll(<PocketEvidenceKind>{
        PocketEvidenceKind.fact,
        PocketEvidenceKind.feeling,
        PocketEvidenceKind.workGoal,
        PocketEvidenceKind.preference,
      }));
      expect(rows.every((row) => row.sourceTurnId == 'typed-1'), isTrue);
      expect(rows.every((row) => row.scope == 'private-character-epoch-7'), isTrue);
      expect(rows.where((row) => row.kind == PocketEvidenceKind.feeling).single.expiryAt, greaterThan(now));
      expect(rows.where((row) => row.kind == PocketEvidenceKind.workGoal).single.topic, contains('月港'));
      expect(rows.where((row) => row.kind == PocketEvidenceKind.fact).single.topic, contains('我家猫'));
    });

    test('export and restore feedback require matching epoch and current valid source', () {
      final source = PerlicaPocketMind(scope: 'epoch-A');
      source.onTurnCommitted(PocketTurn(
        id: 'task-feedback',
        user: '我在做《月港》作品，目标是保持人物语气克制。',
        assistant: '好的。',
        at: now,
      ));
      source.onFeedback('task-feedback', '这个方法不对，请不要这样写');
      final saved = source.exportState();

      final restored = PerlicaPocketMind(scope: 'epoch-A');
      restored.onTurnCommitted(PocketTurn(
        id: 'task-feedback',
        user: '我在做《月港》作品，目标是保持人物语气克制。',
        assistant: '好的。',
        at: now,
      ));
      restored.restoreState(saved, validTurnIds: <String>{'task-feedback'});
      expect(restored.taskSuggestions(), hasLength(1));
      expect(restored.taskSuggestions().single.requiresReview, isTrue);
      expect(restored.taskSuggestions().single.taskScope, contains('月港'));
      restored.onWithdraw('task-feedback');
      expect(restored.taskSuggestions(), isEmpty);

      final wrongEpoch = PerlicaPocketMind(scope: 'epoch-B');
      wrongEpoch.onTurnCommitted(PocketTurn(
        id: 'task-feedback',
        user: '我在做《月港》作品，目标是保持人物语气克制。',
        assistant: '好的。',
        at: now,
      ));
      wrongEpoch.restoreState(saved, validTurnIds: <String>{'task-feedback'});
      expect(wrongEpoch.taskSuggestions(), isEmpty);
      wrongEpoch.restoreState(saved, validTurnIds: <String>{'other-turn'});
      expect(wrongEpoch.taskSuggestions(), isEmpty);
    });

    test('K-aligned synthetic pair rejects cross-task feedback transfer', () {
      final mind = PerlicaPocketMind(scope: 'same-character');
      mind.onTurnCommitted(PocketTurn(
        id: 'task-a',
        user: '作品《月港》目标是保持人物语气克制。',
        assistant: '方案甲。',
        at: now,
      ));
      mind.onTurnCommitted(PocketTurn(
        id: 'task-b',
        user: '作品《雾桥》目标是保持叙事节奏轻快。',
        assistant: '方案乙。',
        at: now,
      ));
      mind.onFeedback('task-a', '这个方法不对，请不要这样写');
      expect(mind.taskSuggestions().map((s) => s.taskScope), <String>['月港']);

      final archive = mind.exportState();
      final reopened = PerlicaPocketMind(scope: 'same-character');
      reopened.onTurnCommitted(PocketTurn(
        id: 'task-a',
        user: '作品《月港》目标是保持人物语气克制。',
        assistant: '方案甲。',
        at: now,
      ));
      reopened.onTurnCommitted(PocketTurn(
        id: 'task-b',
        user: '作品《雾桥》目标是保持叙事节奏轻快。',
        assistant: '方案乙。',
        at: now,
      ));
      reopened.restoreState(archive, validTurnIds: <String>{'task-b'});
      expect(reopened.taskSuggestions(), isEmpty);
    });

    test('archive replay cannot restore feedback to a superseded physical turn', () {
      const characterScope = 'scope-private';
      final old = PocketTurn(
        id: 'old-plan',
        user: '作品《月港》目标是保持人物语气克制。',
        assistant: '旧方案。',
        at: now - 2000,
      );
      final other = PocketTurn(
        id: 'separate-plan',
        user: '作品《雾桥》目标是保持节奏轻快。',
        assistant: '另一方案。',
        at: now - 1000,
      );
      final replacement = PocketTurn(
        id: 'corrected-plan',
        user: '更正月港的目标，改为保持轻松活泼。',
        assistant: '收到更正。',
        at: now,
      );
      final original = PerlicaPocketMind(scope: characterScope);
      original.onTurnCommitted(old);
      original.onTurnCommitted(other);
      original.onFeedback(old.id, '这个方法不对，请不要这样写');
      original.onFeedback(other.id, '这样有帮助，可以继续');
      final staleFeedback = original.exportState();
      expect(original.taskSuggestions(), hasLength(2));

      // The physical archive still contains the old row and its old feedback.
      // Its successful presence on disk is not permission for semantic reuse.
      final history = <PocketTurn>[old, other, replacement];
      final reopened = PerlicaPocketMind(scope: characterScope);
      for (final turn in history) {
        reopened.onTurnCommitted(turn);
      }
      reopened.restoreState(staleFeedback, validTurnIds: history.map((turn) => turn.id).toSet());
      final feedback = reopened.evidenceSnapshot().where((e) => e.kind == PocketEvidenceKind.feedback);
      expect(feedback.map((e) => e.sourceTurnId), <String>[other.id]);
      expect(reopened.taskSuggestions().map((e) => e.taskScope), <String>['雾桥']);
      expect(reopened.exportState()['feedback'].toString(), isNot(contains(old.id)));
      final context = reopened.prepareContext(history, '月港目标是什么？', recall: true).map((turn) => turn.user).join('\n');
      expect(context, contains('保持轻松活泼'));
      expect(context, isNot(contains('请不要这样写')));
      expect(context, isNot(contains('语气克制')));
    });

    test('model affirmation does not create preference or memory evidence', () {
      final mind = PerlicaPocketMind(scope: 'character-A');
      mind.onTurnCommitted(PocketTurn(
        id: 'model-claim',
        user: '你好。',
        assistant: '你通常喜欢简短回答，我会记住。',
        at: now,
      ));
      expect(mind.evidenceSnapshot(), isEmpty);
    });

    test('changing scope clears all evidence before rebuilding new epoch', () {
      final mind = PerlicaPocketMind(scope: 'epoch-old');
      mind.onTurnCommitted(PocketTurn(
        id: 'old',
        user: '请记住：作品名称是雾桥。',
        assistant: '',
        at: now,
      ));
      mind.setScope('epoch-new');
      expect(mind.evidenceSnapshot(), isEmpty);
      expect(mind.exportState()['scope'], 'epoch-new');
    });

    test('initiative is explicit, generic, read-only, and confirmation-required', () {
      final mind = PerlicaPocketMind();
      expect(mind.nextInitiative(configured: true, consent: true), isNull);
      mind.setInitiative(true);
      expect(mind.nextInitiative(configured: false, consent: true), isNull);
      expect(mind.nextInitiative(configured: true, consent: false), isNull);
      final candidate = mind.nextInitiative(configured: true, consent: true)!;
      expect(candidate.needsConfirmation, isTrue);
      expect(candidate.source, contains('未读取'));
      expect(candidate.text, isNot(contains('星桥')));
      expect(mind.nextInitiative(configured: true, consent: true), equals(candidate));
      mind.setInitiative(false);
      expect(mind.nextInitiative(configured: true, consent: true), isNull);
    });

    test('explicit request to revise a recent model draft gives it a non-factual label', () {
      final mind = PerlicaPocketMind();
      final at = now - 1000;
      final history = <PocketTurn>[
        PocketTurn(
          id: 'draft-1',
          user: '帮我写一段月港故事。',
          assistant: '海风掠过月港，灯塔在雾里亮起。',
          at: at,
        ),
      ];
      final context = mind.prepareContext(history, '刚才那版再改得短一点。', recall: true);
      expect(context, hasLength(1));
      expect(context.single.user, contains('模型草案'));
      expect(context.single.user, contains('不是用户事实'));
      expect(context.single.user, contains('海风掠过月港'));

      expect(mind.prepareContext(history, '这次临时聊，不要回看以前。', recall: true), isEmpty);
      mind.onWithdraw('draft-1');
      expect(mind.prepareContext(history, '刚才那版再改一下。', recall: true), isEmpty);
    });

    test('large histories yield at most six user-only records and 6000 UTF-16 units', () {
      final mind = PerlicaPocketMind();
      final history = List<PocketTurn>.generate(
        40,
        (i) => PocketTurn(
          id: 'long-$i',
          user: '写月港故事：${'潮声' * 500}',
          assistant: '助手内容不得进入上下文 ${'灯塔' * 500}',
          at: now - i,
        ),
      );
      final context = mind.prepareContext(history, '月港故事继续写', recall: true);
      expect(context.length, lessThanOrEqualTo(6));
      expect(context.fold<int>(0, (sum, turn) => sum + turn.user.length), lessThanOrEqualTo(6000));
      expect(context.every((turn) => turn.assistant.isEmpty), isTrue);
      expect(context.any((turn) => turn.user.contains('助手内容不得进入上下文')), isFalse);
    });

    test('reset stops all activity and does not restore old context', () {
      final mind = PerlicaPocketMind();
      mind.onTurnCommitted(PocketTurn(
        id: 'r1', user: '我在整理云杉书架。', assistant: '好。', at: now,
      ));
      mind.setInitiative(true);
      mind.reset();
      expect(mind.prepareContext(const [], '云杉书架呢？', recall: true), isEmpty);
      expect(mind.nextInitiative(configured: true, consent: true), isNull);
      mind.onTurnCommitted(PocketTurn(
        id: 'r2', user: '我在整理云杉书架。', assistant: '好。', at: now,
      ));
      expect(mind.prepareContext(const [], '云杉书架呢？', recall: true), isEmpty);
    });
  });
}
