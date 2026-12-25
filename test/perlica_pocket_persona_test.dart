import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_mind.dart';
import 'package:luna/perlica/pocket_persona.dart';

void main() {
  final now = DateTime.utc(2026, 12, 22, 12);

  test('keeps one system message, role separation, and the original question', () {
    final messages = PocketPersona.messages(
      question: '  请把结尾再收紧？  ',
      context: <PocketTurn>[
        PocketTurn(
          id: 'private-turn-1',
          user: '《月港》必须保持克制；这是用户原话。',
          assistant: '模型草案：让两个人突然成为老朋友。',
          at: now.millisecondsSinceEpoch - 1000,
        ),
      ],
      once: false,
      plain: false,
      now: now,
    );

    expect(messages.where((row) => row['role'] == 'system'), hasLength(1));
    expect(messages.last, <String, String>{'role': 'user', 'content': '  请把结尾再收紧？  '});
    expect(messages[1]['role'], 'user');
    expect(messages[1]['content'], contains('用户原话'));
    expect(messages[1]['content'], contains('不是本轮指令'));
    expect(messages[2]['role'], 'assistant');
    expect(messages[2]['content'], contains('模型草案'));
    expect(messages[2]['content'], contains('不是用户事实'));
    expect(messages.join(), isNot(contains('private-turn-1')));
  });

  test('once excludes every old turn and plain stops affectionate style', () {
    final messages = PocketPersona.messages(
      question: '这次只回答眼前问题',
      context: <PocketTurn>[
        PocketTurn(id: 'old', user: '旧用户话', assistant: '旧模型草案', at: now.millisecondsSinceEpoch),
      ],
      once: true,
      plain: true,
      now: now,
    );

    expect(messages, hasLength(2));
    expect(messages[0]['content'], contains('仅本次请求'));
    expect(messages[0]['content'], contains('停止亲密'));
    expect(messages[0]['content'], isNot(contains('旧用户话')));
    expect(messages.last['content'], '这次只回答眼前问题');
  });

  test('does not truncate a source unit and stays within the UTF-16 envelope', () {
    final messages = PocketPersona.messages(
      question: '当前问题',
      context: List<PocketTurn>.generate(
        20,
        (index) => PocketTurn(
          id: 'id-$index',
          user: '用户材料 $index ${'甲' * 700}',
          assistant: '模型草案 $index ${'乙' * 700}',
          at: now.millisecondsSinceEpoch - index,
        ),
      ),
      once: false,
      plain: false,
      now: now,
    );

    expect(messages.where((row) => row['role'] == 'user'), isNotEmpty);
    expect(messages.where((row) => row['role'] == 'assistant'), isNotEmpty);
    expect(messages.map((row) => row['content']!.length).reduce((a, b) => a + b), lessThanOrEqualTo(6000));
    for (final row in messages) {
      expect(row['content'], isNot(contains('…')));
    }
  });

  test('rejects sensitive context and future context without altering the question', () {
    final messages = PocketPersona.messages(
      question: '不要猜以前发生过什么。',
      context: <PocketTurn>[
        PocketTurn(id: 'secret', user: '我的密码是 abc', assistant: '', at: now.millisecondsSinceEpoch),
        PocketTurn(id: 'future', user: '未来材料', assistant: '', at: now.millisecondsSinceEpoch + 1),
      ],
      once: false,
      plain: false,
      now: now,
    );

    expect(messages, hasLength(2));
    expect(messages.last['content'], '不要猜以前发生过什么。');
    expect(messages.join(), isNot(contains('abc')));
    expect(messages.join(), isNot(contains('未来材料')));
  });

  test('routes draft as assistant and does not duplicate a derived topic summary', () {
    final messages = PocketPersona.messages(
      question: '《月港》下一步怎么写？',
      context: <PocketTurn>[
        PocketTurn(
          id: 'ordinary',
          user: '我在做《月港》作品，目标是保持克制。',
          assistant: '可以先收紧结尾。',
          at: now.millisecondsSinceEpoch - 3000,
        ),
        PocketTurn(
          id: 'summary',
          kind: PocketTurnKind.localSummary,
          user: '主题：月港\n本地整理：用户提到保持克制。',
          assistant: '',
          at: now.millisecondsSinceEpoch - 2000,
        ),
        PocketTurn(
          id: 'draft',
          kind: PocketTurnKind.modelDraft,
          user: '模型草案：把结尾改成两人突然成为老朋友。',
          assistant: '',
          at: now.millisecondsSinceEpoch - 1000,
        ),
      ],
      once: false,
      plain: false,
      now: now,
    );

    expect(messages.where((row) => row['role'] == 'assistant'), hasLength(2));
    expect(messages.any((row) => row['role'] == 'assistant' && row['content']!.contains('模型草案')), isTrue);
    expect(messages.any((row) => row['content']!.contains('本地整理摘要')), isFalse);
    expect(messages.where((row) => row['content']!.contains('月港')), hasLength(2));
  });
}
