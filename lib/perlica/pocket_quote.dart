// SPDX-License-Identifier: GPL-3.0-only
//
// Read-only, in-memory quote DTOs for PocketChat.  This file deliberately does
// not know about Flutter, the controller, SQLite, or a provider.  The caller
// resolves the source again immediately before sending and must reject a stale
// quote rather than silently dropping it.

import 'pocket_admission.dart';
import 'pocket_mind.dart';
import 'package:characters/characters.dart';

enum PocketQuotePart { user, assistant }

enum PocketQuoteRejection {
  notArchived,
  notPlainText,
  temporary,
  localReminder,
  withdrawn,
  corrected,
  crossTopic,
  empty,
  unsafeText,
  staleSnapshot,
  authorityChanged,
}

/// The controller-owned, current permission view for a quote operation.
///
/// It contains handles and policy state only; it is not a persistence format.
/// [archivedTurnIds] is the allow-list for the current archive epoch.  A
/// controller can make a new value when the archive, topic, or authority
/// changes and compare it exactly during send-time revalidation.
class PocketQuoteAuthority {
  PocketQuoteAuthority({
    required this.scope,
    required Set<String> archivedTurnIds,
    this.currentTopic = '',
    Map<String, String> turnTopics = const <String, String>{},
    Set<String> withdrawnTurnIds = const <String>{},
    Set<String> correctedTurnIds = const <String>{},
    Set<String> temporaryTurnIds = const <String>{},
    Set<String> localReminderTurnIds = const <String>{},
    this.revision = '',
  })  : archivedTurnIds = Set<String>.unmodifiable(archivedTurnIds),
        turnTopics = Map<String, String>.unmodifiable(turnTopics),
        withdrawnTurnIds = Set<String>.unmodifiable(withdrawnTurnIds),
        correctedTurnIds = Set<String>.unmodifiable(correctedTurnIds),
        temporaryTurnIds = Set<String>.unmodifiable(temporaryTurnIds),
        localReminderTurnIds = Set<String>.unmodifiable(localReminderTurnIds);

  final String scope;
  final Set<String> archivedTurnIds;
  final String currentTopic;
  final Map<String, String> turnTopics;
  final Set<String> withdrawnTurnIds;
  final Set<String> correctedTurnIds;
  final Set<String> temporaryTurnIds;
  final Set<String> localReminderTurnIds;
  final String revision;

  bool operator ==(Object other) => other is PocketQuoteAuthority &&
      other.scope == scope && other.currentTopic == currentTopic &&
      other.revision == revision && _sameSet(other.archivedTurnIds, archivedTurnIds) &&
      _sameMap(other.turnTopics, turnTopics) &&
      _sameSet(other.withdrawnTurnIds, withdrawnTurnIds) &&
      _sameSet(other.correctedTurnIds, correctedTurnIds) &&
      _sameSet(other.temporaryTurnIds, temporaryTurnIds) &&
      _sameSet(other.localReminderTurnIds, localReminderTurnIds);

  @override
  // Keep this stable even though Set/Map iteration order is not part of the
  // authority contract. Equal authorities must have equal hashes; collisions
  // are harmless for this short-lived DTO.
  int get hashCode => Object.hash(
        scope,
        currentTopic,
        revision,
        archivedTurnIds.length,
        turnTopics.length,
        withdrawnTurnIds.length,
        correctedTurnIds.length,
        temporaryTurnIds.length,
        localReminderTurnIds.length,
      );

  static bool _sameSet(Set<String> a, Set<String> b) =>
      a.length == b.length && a.containsAll(b);

  static bool _sameMap(Map<String, String> a, Map<String, String> b) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }
}

/// A non-persisted result.  Rejections are explicit so a UI cannot quietly
/// turn a rejected reference into an unquoted send.
class PocketQuoteSelection {
  const PocketQuoteSelection.accepted(this.quote) : rejection = null;
  const PocketQuoteSelection.rejected(this.rejection) : quote = null;

  final PocketQuote? quote;
  final PocketQuoteRejection? rejection;
  bool get accepted => quote != null;
}

/// A bounded UTF-16 range which is also safe at Dart Unicode code-point
/// boundaries.  The stored text is exactly the text that will be sent.
class PocketQuote {
  const PocketQuote._({
    required this.sourceId,
    required this.part,
    required this.snapshot,
    required this.startUtf16,
    required this.endUtf16,
    required this.authority,
  });

  final String sourceId;
  final PocketQuotePart part;
  final String snapshot;
  final int startUtf16;
  final int endUtf16;
  final PocketQuoteAuthority authority;

  /// Stable UI/message identifier; the part is part of the identity.
  /// This local id is intentionally not part of [wireText].
  String get id => '$sourceId#${part.name}';
  String get turnId => sourceId;
  /// Luna Feed's message id convention (the only id the UI should hand to
  /// Feed callbacks). It is still local metadata and never provider content.
  String get messageId => '$sourceId:${part.name}';

  String get excerpt => snapshot.substring(startUtf16, endUtf16);

  String get label => part == PocketQuotePart.user ? '用户原话' : '助手草稿';

  /// Preview and outgoing body intentionally share the same construction.
  /// The assistant label is a draft marker, never a fact marker.
  String get wireText => '[引用·$label] $excerpt';
  String get previewText => wireText;

  PocketQuoteWire toWire() => PocketQuoteWire(
        id: id,
        text: wireText,
        authority: authority,
      );

  /// Explicit send-time check: re-resolve the source and compare its exact
  /// original text and the complete authority object.  No hash is required.
  PocketQuoteRejection? revalidate({
    required PocketTurn currentTurn,
    required PocketQuoteAuthority currentAuthority,
    DateTime? now,
  }) {
    if (currentAuthority != authority) return PocketQuoteRejection.authorityChanged;
    if (currentTurn.id != sourceId) return PocketQuoteRejection.staleSnapshot;
    final current = part == PocketQuotePart.user ? currentTurn.user : currentTurn.assistant;
    if (current != snapshot) return PocketQuoteRejection.staleSnapshot;
    return _reject(turn: currentTurn, part: part, authority: currentAuthority, now: now);
  }

  static PocketQuoteSelection select({
    required PocketTurn turn,
    required PocketQuotePart part,
    required PocketQuoteAuthority authority,
    int startUtf16 = 0,
    int? endUtf16,
    DateTime? now,
  }) {
    final rejection = _reject(turn: turn, part: part, authority: authority, now: now);
    if (rejection != null) return PocketQuoteSelection.rejected(rejection);
    final text = part == PocketQuotePart.user ? turn.user : turn.assistant;
    final start = _boundary(text, startUtf16.clamp(0, text.length), forward: true);
    final requestedEnd = (endUtf16 ?? text.length).clamp(start, text.length);
    final end = _boundary(text, requestedEnd, forward: false);
    if (end <= start) return const PocketQuoteSelection.rejected(PocketQuoteRejection.empty);
    final boundedEnd = _boundary(text, (start + 400).clamp(start, end), forward: false);
    if (boundedEnd <= start) return const PocketQuoteSelection.rejected(PocketQuoteRejection.empty);
    return PocketQuoteSelection.accepted(PocketQuote._(
      sourceId: turn.id,
      part: part,
      snapshot: text,
      startUtf16: start,
      endUtf16: boundedEnd,
      authority: authority,
    ));
  }

  static PocketQuoteRejection? _reject({
    required PocketTurn turn,
    required PocketQuotePart part,
    required PocketQuoteAuthority authority,
    DateTime? now,
  }) {
    if (!authority.archivedTurnIds.contains(turn.id)) return PocketQuoteRejection.notArchived;
    if (authority.withdrawnTurnIds.contains(turn.id)) return PocketQuoteRejection.withdrawn;
    if (authority.correctedTurnIds.contains(turn.id)) return PocketQuoteRejection.corrected;
    if (authority.temporaryTurnIds.contains(turn.id)) return PocketQuoteRejection.temporary;
    if (authority.localReminderTurnIds.contains(turn.id)) return PocketQuoteRejection.localReminder;
    if (turn.kind != PocketTurnKind.ordinary || turn.userSticker != null || turn.assistantSticker != null ||
        turn.userVoice != null || turn.userPhoto != null) {
      return PocketQuoteRejection.notPlainText;
    }
    final clock = now ?? DateTime.now();
    if (PerlicaPocketMind.hasExpiredFeeling(
        turn.user, turn.at, clock.millisecondsSinceEpoch)) {
      return PocketQuoteRejection.unsafeText;
    }
    final text = part == PocketQuotePart.user ? turn.user : turn.assistant;
    if (text.trim().isEmpty) return PocketQuoteRejection.empty;
    if (pocketAdmission(text) != PocketAdmission.ordinary ||
        !PerlicaPocketMind.isRecallSafeText(text)) {
      return PocketQuoteRejection.unsafeText;
    }
    if (!_topicAllowed(turn, authority)) return PocketQuoteRejection.crossTopic;
    return null;
  }

  static bool _topicAllowed(PocketTurn turn, PocketQuoteAuthority authority) {
    final current = _normalize(authority.currentTopic);
    if (current.isEmpty) return true;
    final mapped = authority.turnTopics[turn.id];
    if (mapped != null) return _normalize(mapped) == current;
    final text = _normalize('${turn.user} ${turn.assistant}');
    return text.contains(current);
  }

  static String _normalize(String value) => value.toLowerCase().replaceAll(RegExp(r'\s+'), '');

  static int _boundary(String text, int index, {required bool forward}) {
    var start = 0;
    for (final cluster in text.characters) {
      final end = start + cluster.length;
      if (index == start || index == end) return index;
      if (index < end) return forward ? end : start;
      start = end;
    }
    return start;
  }
}

/// Separate wire authority: the outgoing labelled text is visible, while the
/// authority remains a local object for the controller's immediate re-check.
class PocketQuoteWire {
  const PocketQuoteWire({required this.id, required this.text, required this.authority});

  final String id;
  final String text;
  final PocketQuoteAuthority authority;
}
