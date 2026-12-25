// SPDX-License-Identifier: GPL-3.0-only
//
// Pure-Dart, foreground-only initiative selector for the mobile pocket.
// It proposes a local candidate; it never calls a provider, schedules work,
// writes a turn, or claims that an action happened.

import 'pocket_mind.dart';

/// Conservative, source-linked proactive decision layer.
///
/// [PocketAgenda] deliberately accepts the already-authorised evidence rows
/// from the controller.  It does not infer facts from free text and does not
/// make a task out of ordinary facts, preferences, or feelings.  Only a
/// current, scoped [PocketEvidenceKind.workGoal] (optionally supported by a
/// current feedback row) can produce a generic invitation.
class PocketAgenda {
  PocketAgenda();

  static const int _schema = 1;
  // Undated work goals are intentionally bounded.  A process restart must not
  // turn an old, never-expiring row into a fresh proactive interruption.
  static const Duration _undatedWorkGoalMaxAge = Duration(days: 7);
  String? _scope;
  String? _shownDate;
  String? _shownFingerprint;
  String? _dismissedDate;
  String? _dismissedFingerprint;
  String? _lastSelectionFingerprint;
  String? _lastSelectionSource;

  /// Select one local notification candidate, or stay quiet.
  ///
  /// This is intentionally a stricter subset of the desktop K selector:
  /// evidence rows are the mobile authority, so priority/deadline/waiting are
  /// bounded lexical signals on a source-linked work goal rather than a claim
  /// that a real task was scheduled.  Ties use the older evidence row first.
  PocketInitiativeCandidate? choose({
    required List<PocketEvidence> evidence,
    required DateTime now,
    required String scope,
    required bool enabled,
    required bool foreground,
    required bool busy,
    bool userActive = false,
    bool inputActive = false,
    bool modalOpen = false,
    bool justClosed = false,
    bool quiet = false,
    bool includeShown = false,
  }) {
    final normalizedScope = scope.trim();
    if (!enabled || !foreground || busy || userActive || inputActive || modalOpen ||
        justClosed || quiet || normalizedScope.isEmpty || _night(now)) {
      return null;
    }

    if (_scope != null && _scope != normalizedScope) {
      // A controller scope is an identity boundary.  Never carry a displayed
      // or dismissed candidate into another session/persona scope.
      _shownDate = null;
      _shownFingerprint = null;
      _dismissedDate = null;
      _dismissedFingerprint = null;
      _lastSelectionFingerprint = null;
      _lastSelectionSource = null;
    }

    final today = _date(now);
    // Dismissal is a one-day quiet guard.  A displayed source is suppressed
    // below by its stable source fingerprint; a new explicit evidence row can
    // therefore replace it without leaking the old text.
    if (_dismissedDate == today) return null;

    final nowMs = now.millisecondsSinceEpoch;
    final rows = evidence
        .where((row) => row.scope == normalizedScope &&
            row.state == PocketEvidenceState.current &&
            row.sourceTurnId.trim().isNotEmpty &&
            row.at <= nowMs &&
            _isFresh(row, nowMs))
        .toList(growable: false);

    final goals = rows
        .where((row) => row.kind == PocketEvidenceKind.workGoal && _isActionGoal(row))
        .toList(growable: false);
    if (goals.isEmpty || _hasConflict(goals)) return null;

    // A feedback row can refine a current stage, but it cannot create a task
    // by itself.  Keep it in the fingerprint so a genuinely new feedback row
    // is distinguishable on a later day without exposing its private text.
    final feedback = rows.where((row) =>
        row.kind == PocketEvidenceKind.feedback &&
        // PerlicaPocketMind links feedback to the committed source turn, not
        // to the generated workGoal evidence id.  Preserve that exact source
        // relationship instead of guessing from topic text.
        goals.any((goal) => row.dependsOn.contains(goal.sourceTurnId))).toList(growable: false);

    final ranked = [...goals]..sort((a, b) {
      final priority = _priority(b, now).compareTo(_priority(a, now));
      if (priority != 0) return priority;
      // Same score: the oldest waiting eligible row gets service first.
      final waiting = a.at.compareTo(b.at);
      if (waiting != 0) return waiting;
      return a.id.compareTo(b.id);
    });
    final selected = ranked.first;
    final fingerprint = _fingerprint(selected, feedback);
    // A previously shown or dismissed source remains quiet until its source
    // evidence changes, even across a local date boundary.
    if (!includeShown && _shownFingerprint == fingerprint ||
        (_dismissedDate == today && _dismissedFingerprint == fingerprint)) return null;

    _scope = normalizedScope;
    _lastSelectionFingerprint = fingerprint;
    final hasFeedback = feedback.any((row) => row.dependsOn.contains(selected.sourceTurnId));
    final kind = _candidateKind(selected, hasFeedback);
    final candidate = PocketInitiativeCandidate(
      title: kind.title,
      text: kind.text,
      sourceId: selected.id,
      // IDs are source handles, not private evidence bodies.  The caller can
      // audit/validate them without exposing the selected text in the card.
      source: '来源ID：${selected.id}'
          '${hasFeedback ? ';反馈ID：${feedback.where((row) => row.dependsOn.contains(selected.sourceTurnId)).map((row) => row.id).join(",")}' : ''}',
      needsConfirmation: true,
    );
    _lastSelectionSource = candidate.source;
    return candidate;
  }

  /// Records that a candidate was actually shown in the foreground.
  /// Repeated calls are harmless and do not perform any external action.
  void shown(PocketInitiativeCandidate candidate, DateTime now) {
    if (candidate.source.trim().isEmpty ||
        _lastSelectionFingerprint == null ||
        _lastSelectionSource != candidate.source) return;
    _shownDate = _date(now);
    _shownFingerprint = _lastSelectionFingerprint;
  }

  /// Dismissal is a local one-day quiet/revocation guard.
  void dismiss(DateTime now) {
    _dismissedDate = _date(now);
    // After restore there may be no in-memory choose() call, but a previously
    // shown source is still the exact candidate the user dismissed.
    _dismissedFingerprint = _lastSelectionFingerprint ?? _shownFingerprint;
  }

  /// Forget all local initiative state.  This does not touch mind history.
  void clear() {
    _scope = null;
    _shownDate = null;
    _shownFingerprint = null;
    _dismissedDate = null;
    _dismissedFingerprint = null;
    _lastSelectionFingerprint = null;
    _lastSelectionSource = null;
  }

  Map<String, Object?> exportState() => <String, Object?>{
        'schema': _schema,
        'scope': _scope,
        'shownDate': _shownDate,
        'shownFingerprint': _shownFingerprint,
        'dismissedDate': _dismissedDate,
        'dismissedFingerprint': _dismissedFingerprint,
      };

  /// Restores only the small, non-sensitive local guard state.
  /// Malformed or foreign snapshots fail closed by clearing the agenda.
  void restoreState(Map<String, Object?> state) {
    clear();
    try {
      const keys = <String>{
        'schema',
        'scope',
        'shownDate',
        'shownFingerprint',
        'dismissedDate',
        'dismissedFingerprint',
      };
      if (state.keys.any((key) => !keys.contains(key)) || state['schema'] != _schema) return;
      final scope = state['scope'];
      final shownDate = state['shownDate'];
      final fingerprint = state['shownFingerprint'];
      final dismissedDate = state['dismissedDate'];
      final dismissedFingerprint = state['dismissedFingerprint'];
      if (scope != null && (scope is! String || scope.trim().isEmpty)) return;
      if (shownDate != null && !_validDate(shownDate)) return;
      if (dismissedDate != null && !_validDate(dismissedDate)) return;
      if (fingerprint != null && (fingerprint is! String || fingerprint.length > 4000)) return;
      if (dismissedFingerprint != null &&
          (dismissedFingerprint is! String || dismissedFingerprint.length > 4000)) return;
      _scope = scope as String?;
      _shownDate = shownDate as String?;
      _shownFingerprint = fingerprint as String?;
      _dismissedDate = dismissedDate as String?;
      _dismissedFingerprint = dismissedFingerprint as String?;
    } catch (_) {
      clear();
    }
  }

  static bool _night(DateTime now) => now.hour >= 22 || now.hour < 7;

  static String _date(DateTime value) {
    final local = value.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)}';
  }

  static bool _validDate(Object? value) =>
      value is String && RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value);

  static bool _isFresh(PocketEvidence row, int nowMs) {
    if (row.expiryAt != null) return row.expiryAt! > nowMs;
    if (row.kind != PocketEvidenceKind.workGoal) return true;
    final age = nowMs - row.at;
    return age <= _undatedWorkGoalMaxAge.inMilliseconds;
  }

  static bool _isActionGoal(PocketEvidence row) {
    final text = '${row.topic} ${row.text}';
    return RegExp(
      r'(?:目标|计划|下一步|接下来|进度|完成|继续|需要|希望|必须|保持|安排|处理|核对|准备|做到|截止|今天|明天)',
    ).hasMatch(text);
  }

  static bool _hasConflict(List<PocketEvidence> goals) {
    final byTopic = <String, List<PocketEvidence>>{};
    for (final row in goals) {
      final key = _norm(row.topic);
      if (key.isEmpty) continue;
      (byTopic[key] ??= <PocketEvidence>[]).add(row);
    }
    for (final rows in byTopic.values) {
      if (rows.length < 2) continue;
      final texts = rows.map((row) => _norm(row.text)).toSet();
      // Identical duplicate rows are harmless; differing current statements
      // cannot be safely resolved by recency alone.
      if (texts.length > 1) return true;
    }
    return false;
  }

  static int _priority(PocketEvidence row, DateTime now) {
    final text = '${row.topic} ${row.text}';
    var score = 1;
    if (RegExp(r'(?:截止|今天|明天|尽快|优先|马上|到期)').hasMatch(text)) score += 3;
    if (RegExp(r'(?:下一步|接下来|目前|进度|继续)').hasMatch(text)) score += 2;
    // A clearly stale day cue is not made urgent by lexical scoring.
    if (RegExp(r'(?:昨天|前天|已过期|过期)').hasMatch(text)) score -= 4;
    final age = now.millisecondsSinceEpoch - row.at;
    if (age > 0) score += age ~/ const Duration(days: 1).inMilliseconds > 0 ? 1 : 0;
    return score;
  }

  static String _norm(String value) => value.toLowerCase().replaceAll(RegExp(r'\s+'), '');

  static String _fingerprint(PocketEvidence goal, List<PocketEvidence> feedback) {
    final parts = <String>[
      goal.id,
      goal.sourceTurnId,
      ...feedback
          .where((row) => row.dependsOn.contains(goal.sourceTurnId))
          .map((row) => '${row.id}:${row.sourceTurnId}')
    ];
    return parts.join('|');
  }

  static ({String title, String text}) _candidateKind(
    PocketEvidence goal,
    bool hasFeedback,
  ) {
    final text = '${goal.topic} ${goal.text}';
    if (hasFeedback) {
      return (
        title: '复核相关反馈',
        text: '如果你愿意，可以复核与当前事项相关的本人反馈是否仍适用；不会自动执行。',
      );
    }
    if (RegExp(r'(?:下一步|接下来)').hasMatch(text)) {
      return (
        title: '核对下一步',
        text: '如果你愿意，可以核对已记录的下一步是否仍适用；不会自动执行。',
      );
    }
    if (RegExp(r'(?:进度|完成|继续|目前)').hasMatch(text)) {
      return (
        title: '看看当前进度',
        text: '如果你愿意，可以看看当前进度并确认下一步；不会自动执行。',
      );
    }
    return (
      title: '确认当前计划',
      text: '如果你愿意，可以确认当前计划是否仍适用；不会自动执行。',
    );
  }

}
