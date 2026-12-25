import 'dart:io';

import 'package:flutter/services.dart';

/// One user-selected, ordinary-text Perlica turn kept on this device.
///
/// This type deliberately contains only the two successful text sides and the
/// time at which the pair was committed. It is never used as model context.
class PerlicaHistoryEntry {
  const PerlicaHistoryEntry({
    required this.atMs,
    required this.userText,
    required this.assistantText,
  });

  final int atMs;
  final String userText;
  final String assistantText;
}

class PerlicaHistoryStatus {
  const PerlicaHistoryStatus({
    required this.enabled,
    required this.consented,
    required this.count,
    this.latestAtMs,
  });

  final bool enabled;
  final bool consented;
  final int count;
  final int? latestAtMs;
}

/// The opt-in, local-only history for the Perlica computer companion.
///
/// The native side owns the encrypted file and is the final policy gate. The
/// Dart flags are intentionally fail-closed: callers must explicitly mark a
/// pair as ordinary text, known-successful, and non-ephemeral before it can be
/// persisted. Nothing returned here is sent to a model or a network service.
class PerlicaHistory {
  const PerlicaHistory._();

  static const MethodChannel _channel = MethodChannel(
    'com.luna.luna/perlica_history',
  );

  static Future<PerlicaHistoryStatus> status() async {
    final raw = await _invoke<Map<Object?, Object?>>('getStatus');
    final enabled = raw['enabled'];
    final consented = raw['consented'];
    final count = raw['count'];
    final latest = raw['latestAtMs'];
    if (enabled is! bool ||
        consented is! bool ||
        count is! int ||
        count < 0 ||
        (latest != null && latest is! int)) {
      throw _invalidReply('getStatus');
    }
    return PerlicaHistoryStatus(
      enabled: enabled,
      consented: consented,
      count: count,
      latestAtMs: latest as int?,
    );
  }

  static Future<List<PerlicaHistoryEntry>> loadEntries() async {
    final raw = await _invoke<List<Object?>>('loadEntries');
    final entries = <PerlicaHistoryEntry>[];
    for (final item in raw) {
      if (item is! Map<Object?, Object?>) throw _invalidReply('loadEntries');
      final atMs = item['atMs'];
      final user = item['userText'];
      final assistant = item['assistantText'];
      if (atMs is! int ||
          user is! String ||
          assistant is! String ||
          user.trim().isEmpty ||
          assistant.trim().isEmpty) {
        throw _invalidReply('loadEntries');
      }
      entries.add(
        PerlicaHistoryEntry(
          atMs: atMs,
          userText: user,
          assistantText: assistant,
        ),
      );
    }
    return List.unmodifiable(entries);
  }

  /// Enables or disables recording. Enabling requires the exact consent text
  /// to have been shown and affirmatively accepted by the user.
  static Future<void> setEnabled(
    bool enabled, {
    bool exactConsent = false,
  }) async {
    await _invokeMutation('setEnabled', <String, Object?>{
      'enabled': enabled,
      'exactConsent': exactConsent,
    });
  }

  /// Saves exactly one completed ordinary-text pair, if every gate is true.
  ///
  /// The defaults are deliberately rejecting. In particular, a caller must
  /// pass `ordinaryText: true` and `resultKnown: true`; synthetic, ephemeral,
  /// option, quote, preview, and token material is never accepted.
  static Future<bool> saveSuccessfulPair({
    required String userText,
    required String assistantText,
    bool ordinaryText = false,
    bool resultKnown = false,
    bool isSynthetic = false,
    bool isEphemeral = false,
    bool isOption = false,
    bool isQuote = false,
    bool isPreview = false,
    bool isToken = false,
  }) async {
    final raw = await _invoke<Object?>('saveSuccessfulPair', <String, Object?>{
      'userText': userText,
      'assistantText': assistantText,
      'ordinaryText': ordinaryText,
      'resultKnown': resultKnown,
      'isSynthetic': isSynthetic,
      'isEphemeral': isEphemeral,
      'isOption': isOption,
      'isQuote': isQuote,
      'isPreview': isPreview,
      'isToken': isToken,
    });
    if (raw is! bool) throw _invalidReply('saveSuccessfulPair');
    return raw;
  }

  static Future<void> clear() async {
    await _invokeMutation('clear');
  }

  static Future<T> _invoke<T>(String method, [Object? arguments]) async {
    try {
      final value = await _channel.invokeMethod<Object?>(method, arguments);
      if (value is! T) throw _invalidReply(method);
      return value;
    } on MissingPluginException {
      if (Platform.isAndroid) rethrow;
      // Widget/unit tests have no Android host; keep them deterministic.
      if (T == Map<Object?, Object?>) return <Object?, Object?>{} as T;
      if (T == List<Object?>) return <Object?>[] as T;
      if (T == bool) return false as T;
      rethrow;
    }
  }

  static Future<void> _invokeMutation(
    String method, [
    Map<String, Object?>? arguments,
  ]) async {
    final value = await _invoke<Object?>(method, arguments);
    if (value != true) throw _invalidReply(method);
  }

  static PlatformException _invalidReply(String method) => PlatformException(
    code: 'INVALID_PERLICA_HISTORY_RESPONSE',
    message: 'Unexpected reply from $method.',
  );
}
