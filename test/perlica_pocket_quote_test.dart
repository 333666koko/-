import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_mind.dart';
import 'package:luna/perlica/pocket_quote.dart';

void main() {
  final now = DateTime.utc(2026, 12, 23, 1);

  PocketTurn turn(String id, {String user = '月港的用户原话', String assistant = '模型草案'}) =>
      PocketTurn(id: id, user: user, assistant: assistant, at: now.millisecondsSinceEpoch);

  PocketQuoteAuthority authority({String topic = '月港', Set<String>? archived}) =>
      PocketQuoteAuthority(
        scope: 'pocket',
        archivedTurnIds: archived ?? const {'t1'},
        currentTopic: topic,
        revision: 'r1',
      );

  test('one turn exposes independently identified user and assistant quotes', () {
    final row = turn('t1');
    final a = PocketQuote.select(turn: row, part: PocketQuotePart.user, authority: authority());
    final b = PocketQuote.select(turn: row, part: PocketQuotePart.assistant, authority: authority());
    expect(a.accepted, isTrue);
    expect(b.accepted, isTrue);
    expect(a.quote!.id, 't1#user');
    expect(a.quote!.messageId, 't1:user');
    expect(b.quote!.messageId, 't1:assistant');
    expect(a.quote!.wireText, a.quote!.previewText);
    expect(a.quote!.wireText, isNot(contains('t1')));
    expect(b.quote!.wireText, contains('助手草稿'));
  });

  test('only current archived ordinary text is selectable', () {
    final base = authority();
    expect(PocketQuote.select(turn: turn('missing'), part: PocketQuotePart.user, authority: base).rejection,
        PocketQuoteRejection.notArchived);
    expect(PocketQuote.select(
      turn: PocketTurn(id: 't1', user: 'x', assistant: 'y', at: now.millisecondsSinceEpoch,
          kind: PocketTurnKind.modelDraft),
      part: PocketQuotePart.user,
      authority: base,
    ).rejection, PocketQuoteRejection.notPlainText);
    expect(PocketQuote.select(turn: turn('t1'), part: PocketQuotePart.user,
        authority: PocketQuoteAuthority(scope: 'pocket', archivedTurnIds: const {'t1'},
            temporaryTurnIds: const {'t1'})).rejection, PocketQuoteRejection.temporary);
  });

  test('withdrawn, corrected, reminder, and cross-topic rows fail closed', () {
    expect(PocketQuote.select(turn: turn('t1'), part: PocketQuotePart.user,
        authority: PocketQuoteAuthority(scope: 'pocket', archivedTurnIds: const {'t1'},
            withdrawnTurnIds: const {'t1'})).rejection, PocketQuoteRejection.withdrawn);
    expect(PocketQuote.select(turn: turn('t1'), part: PocketQuotePart.user,
        authority: PocketQuoteAuthority(scope: 'pocket', archivedTurnIds: const {'t1'},
            correctedTurnIds: const {'t1'})).rejection, PocketQuoteRejection.corrected);
    expect(PocketQuote.select(turn: turn('t1', user: '另一话题'), part: PocketQuotePart.user,
        authority: PocketQuoteAuthority(scope: 'pocket', archivedTurnIds: const {'t1'},
            currentTopic: '月港', localReminderTurnIds: const {'t1'})).rejection,
        PocketQuoteRejection.localReminder);
    expect(PocketQuote.select(turn: turn('t1', user: '另一话题'), part: PocketQuotePart.user,
        authority: authority()).rejection, PocketQuoteRejection.crossTopic);
  });

  test('range is bounded to 400 UTF-16 units without splitting a surrogate pair', () {
    final row = turn('t1', user: '月港 ${'😀' * 300}');
    final result = PocketQuote.select(turn: row, part: PocketQuotePart.user, authority: authority());
    final quote = result.quote!;
    expect(quote.endUtf16 - quote.startUtf16, lessThanOrEqualTo(400));
    expect(quote.excerpt.runes.length, greaterThan(0));
    expect(quote.wireText, contains(quote.excerpt));
  });

  test('send-time revalidation compares exact text and authority; it never drops silently', () {
    final row = turn('t1');
    final quote = PocketQuote.select(turn: row, part: PocketQuotePart.user, authority: authority()).quote!;
    expect(quote.revalidate(currentTurn: row, currentAuthority: authority()), isNull);
    expect(quote.revalidate(
      currentTurn: turn('t1', user: '月港的用户原话已更正'),
      currentAuthority: authority(),
    ), PocketQuoteRejection.staleSnapshot);
    expect(quote.revalidate(currentTurn: row, currentAuthority: PocketQuoteAuthority(
      scope: 'pocket', archivedTurnIds: const {'t1'}, currentTopic: '月港', revision: 'r2')),
      PocketQuoteRejection.authorityChanged);
  });

  test('expired self-reported feelings are not quoteable', () {
    final old = PocketTurn(
      id: 't1',
      user: '我今天很累',
      assistant: '月港的回复',
      at: now.subtract(const Duration(days: 2)).millisecondsSinceEpoch,
    );
    final result = PocketQuote.select(
      turn: old,
      part: PocketQuotePart.user,
      authority: authority(),
      now: now,
    );
    expect(result.rejection, PocketQuoteRejection.unsafeText);
  });
}
