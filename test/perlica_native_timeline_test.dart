import 'package:flutter_test/flutter_test.dart';
import 'package:luna/models/luna_chat_models.dart';
import 'package:luna/perlica/perlica_history.dart';
import 'package:luna/perlica/perlica_native_timeline.dart';

void main() {
  test('projects local history into user/assistant native messages', () {
    final rows = PerlicaNativeTimeline.project([
      PerlicaHistoryEntry(
        atMs: 10,
        userText: '旧问题',
        assistantText: '旧回答',
      ),
    ]);
    expect(rows, hasLength(2));
    expect(rows.first.sender, LunaMessageSender.user);
    expect(rows.first.text, '旧问题');
    expect(rows.last.sender, LunaMessageSender.ai);
    expect(rows.last.sentAtMs, 10);
  });

  test('search filters history but retains current turn', () {
    final current = const LunaChatMessage(
      id: 'current',
      sender: LunaMessageSender.user,
      text: '本轮新消息',
    );
    final rows = PerlicaNativeTimeline.project([
      const PerlicaHistoryEntry(
        atMs: 10,
        userText: '旧问题 alpha',
        assistantText: '旧回答',
      ),
      const PerlicaHistoryEntry(
        atMs: 20,
        userText: '另一个问题',
        assistantText: '无关回答',
      ),
    ], current: [current], query: 'alpha');
    expect(rows.map((m) => m.id), contains('current'));
    expect(rows.map((m) => m.text), contains('旧问题 alpha'));
    expect(rows.map((m) => m.text), isNot(contains('另一个问题')));
  });

  test('avoids rendering a persisted copy of current pair twice', () {
    final current = [
      const LunaChatMessage(
        id: 'u',
        sender: LunaMessageSender.user,
        text: 'same',
      ),
      const LunaChatMessage(
        id: 'a',
        sender: LunaMessageSender.ai,
        text: 'answer',
      ),
    ];
    final rows = PerlicaNativeTimeline.project([
      const PerlicaHistoryEntry(
        atMs: 10,
        userText: 'same',
        assistantText: 'answer',
      ),
    ], current: current);
    expect(rows, hasLength(2));
    expect(rows.map((m) => m.id), ['u', 'a']);
  });
}
