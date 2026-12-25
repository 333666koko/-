// SPDX-License-Identifier: GPL-3.0-only
import 'package:luna/models/luna_chat_models.dart';
import 'package:luna/perlica/perlica_history.dart';
import 'package:luna/perlica/sync_models.dart';

/// Projects explicitly-authorized, device-local history into Luna's read-only
/// native feed. It never creates a transport payload or model context.
abstract final class PerlicaNativeTimeline {
  /// Project only a current, authorized computer snapshot. Keep each pair in
  /// sequence order; never infer a reply or carry old pages into a new version.
  static List<LunaChatMessage> projectSync(PerlicaSyncSnapshot snapshot) {
    if (snapshot.status != PerlicaSyncStatus.connected ||
        !snapshot.timeline.enabled) return const [];
    return List.unmodifiable([
      for (final turn in snapshot.timeline.turns) ...[
        LunaChatMessage(
          id: 'sync_${turn.id}_u',
          sender: LunaMessageSender.user,
          text: turn.user,
          sentAtMs: turn.at,
        ),
        LunaChatMessage(
          id: 'sync_${turn.id}_a',
          sender: LunaMessageSender.ai,
          text: turn.assistant,
          sentAtMs: turn.at,
        ),
      ],
    ]);
  }

  static List<LunaChatMessage> project(
    List<PerlicaHistoryEntry> entries, {
    List<LunaChatMessage> current = const [],
    String query = '',
  }) {
    final existingPairs = <String>{};
    for (var i = 0; i + 1 < current.length; i++) {
      final user = current[i];
      final assistant = current[i + 1];
      if (user.isUser && !assistant.isUser) {
        existingPairs.add(_pair(user.text, assistant.text));
      }
    }
    final needle = query.trim().toLowerCase();
    final result = <LunaChatMessage>[];
    final used = <String>{for (final message in current) message.id};
    var index = 0;
    for (final entry in entries) {
      if (existingPairs.contains(_pair(entry.userText, entry.assistantText))) {
        index++;
        continue;
      }
      if (needle.isNotEmpty &&
          !entry.userText.toLowerCase().contains(needle) &&
          !entry.assistantText.toLowerCase().contains(needle)) {
        index++;
        continue;
      }
      final base = 'perlica_history_${entry.atMs}_$index';
      var userId = '${base}_u';
      var aiId = '${base}_a';
      var suffix = 0;
      while (used.contains(userId) || used.contains(aiId)) {
        suffix++;
        userId = '${base}_${suffix}_u';
        aiId = '${base}_${suffix}_a';
      }
      used.addAll([userId, aiId]);
      result
        ..add(LunaChatMessage(
          id: userId,
          sender: LunaMessageSender.user,
          text: entry.userText,
          sentAtMs: entry.atMs,
        ))
        ..add(LunaChatMessage(
          id: aiId,
          sender: LunaMessageSender.ai,
          text: entry.assistantText,
          sentAtMs: entry.atMs,
        ));
      index++;
    }
    return List.unmodifiable([...result, ...current]);
  }

  static String _pair(String user, String assistant) => '$user\u0000$assistant';
}
