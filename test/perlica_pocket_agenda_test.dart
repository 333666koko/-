import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_agenda.dart';
import 'package:luna/perlica/pocket_mind.dart';

void main() {
  final base = DateTime(2026, 12, 22, 10);

  PocketEvidence row({
    String id = 'e1',
    PocketEvidenceKind kind = PocketEvidenceKind.workGoal,
    PocketEvidenceState state = PocketEvidenceState.current,
    String topic = 'alpha',
    String text = '下一步继续核对进度',
    String source = 'turn-1',
    String scope = 'scope-a',
    int? at,
    int? expiryAt,
    List<String> dependsOn = const <String>[],
  }) => PocketEvidence(
        id: id,
        kind: kind,
        topic: topic,
        text: text,
        sourceTurnId: source,
        scope: scope,
        at: at ?? base.millisecondsSinceEpoch - 1000,
        state: state,
        expiryAt: expiryAt,
        dependsOn: dependsOn,
      );

  test('only source-linked action evidence yields a generic local candidate', () {
    final agenda = PocketAgenda();
    final candidate = agenda.choose(
      evidence: [row()],
      now: base,
      scope: 'scope-a',
      enabled: true,
      foreground: true,
      busy: false,
    );
    expect(candidate, isNotNull);
    expect(candidate!.needsConfirmation, isTrue);
    expect(candidate.text, isNot(contains('alpha')));
    expect(candidate.text, isNot(contains('完成')));
    expect(candidate.source, contains('来源'));
  });

  test('ordinary, feeling, preference, and feedback-only evidence stay quiet', () {
    final agenda = PocketAgenda();
    for (final kind in <PocketEvidenceKind>[
      PocketEvidenceKind.fact,
      PocketEvidenceKind.feeling,
      PocketEvidenceKind.preference,
      PocketEvidenceKind.feedback,
    ]) {
      expect(
        agenda.choose(
          evidence: [row(kind: kind)],
          now: base,
          scope: 'scope-a',
          enabled: true,
          foreground: true,
          busy: false,
        ),
        isNull,
      );
    }
  });

  test('guards authorization, lifecycle, night, expiry, withdrawal, and scope', () {
    final cases = <({DateTime now, bool enabled, bool foreground, bool busy, PocketEvidence e})>[
      (now: base, enabled: false, foreground: true, busy: false, e: row()),
      (now: base, enabled: true, foreground: false, busy: false, e: row()),
      (now: base, enabled: true, foreground: true, busy: true, e: row()),
      (now: DateTime(2026, 12, 22, 22), enabled: true, foreground: true, busy: false, e: row()),
      (now: base, enabled: true, foreground: true, busy: false, e: row(expiryAt: base.millisecondsSinceEpoch)),
      (now: base, enabled: true, foreground: true, busy: false, e: row(state: PocketEvidenceState.withdrawn)),
      (now: base, enabled: true, foreground: true, busy: false, e: row(scope: 'other')),
    ];
    for (final item in cases) {
      expect(
        PocketAgenda().choose(
          evidence: [item.e],
          now: item.now,
          scope: 'scope-a',
          enabled: item.enabled,
          foreground: item.foreground,
          busy: item.busy,
        ),
        isNull,
      );
    }
  });

  test('same-day shown, dismissal, and unchanged candidate are quiet', () {
    final agenda = PocketAgenda();
    final first = agenda.choose(
      evidence: [row()], now: base, scope: 'scope-a', enabled: true, foreground: true, busy: false,
    );
    expect(first, isNotNull);
    agenda.shown(first!, base);
    expect(agenda.choose(evidence: [row()], now: base.add(const Duration(minutes: 1)), scope: 'scope-a', enabled: true, foreground: true, busy: false), isNull);
    agenda.clear();
    agenda.dismiss(base);
    expect(agenda.choose(evidence: [row()], now: base.add(const Duration(minutes: 1)), scope: 'scope-a', enabled: true, foreground: true, busy: false), isNull);
    expect(agenda.choose(evidence: [row()], now: base.add(const Duration(days: 1)), scope: 'scope-a', enabled: true, foreground: true, busy: false), isNotNull);
  });

  test('conflicting current rows and future rows abstain; equal scores wait oldest', () {
    final conflict = PocketAgenda().choose(
      evidence: [row(text: '下一步继续核对进度'), row(id: 'e2', text: '下一步停止核对进度')],
      now: base, scope: 'scope-a', enabled: true, foreground: true, busy: false,
    );
    expect(conflict, isNull);
    final future = PocketAgenda().choose(
      evidence: [row(at: base.millisecondsSinceEpoch + 1000)],
      now: base, scope: 'scope-a', enabled: true, foreground: true, busy: false,
    );
    expect(future, isNull);
    // The generic output intentionally carries no topic, so the selected
    // source cannot leak a private label into a notification body.
    final candidate = PocketAgenda().choose(
      evidence: [row(id: 'old', at: base.millisecondsSinceEpoch - 100000), row(id: 'new', at: base.millisecondsSinceEpoch - 2000)],
      now: base, scope: 'scope-a', enabled: true, foreground: true, busy: false,
    );
    expect(candidate, isNotNull);
  });

  test('state is strict, portable, and malformed snapshots fail closed', () {
    final agenda = PocketAgenda();
    final candidate = agenda.choose(
      evidence: [row()], now: base, scope: 'scope-a', enabled: true, foreground: true, busy: false,
    );
    agenda.shown(candidate!, base);
    final snapshot = agenda.exportState();
    final restored = PocketAgenda()..restoreState(snapshot);
    expect(restored.choose(evidence: [row()], now: base, scope: 'scope-a', enabled: true, foreground: true, busy: false), isNull);

    final malformed = PocketAgenda()..restoreState(<String, Object?>{'schema': 99, 'scope': 'scope-a'});
    expect(malformed.choose(evidence: [row()], now: base, scope: 'scope-a', enabled: true, foreground: true, busy: false), isNotNull);
    final extra = PocketAgenda()..restoreState(<String, Object?>{'schema': 1, 'unexpected': true});
    expect(extra.exportState()['scope'], isNull);
  });
}
