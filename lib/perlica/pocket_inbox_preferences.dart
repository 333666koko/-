import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// The entire durable inbox metadata for this device's private Pocket chat.
/// No card ID, timestamp, content, archive revision or model permission fits
/// this schema. It is deliberately not a normal Luna role preference.
@immutable
class PocketInboxDisplayOptions {
  const PocketInboxDisplayOptions({
    this.pinned = false,
    this.showActivity = false,
  });

  final bool pinned;
  final bool showActivity;
}

abstract interface class PocketInboxPreferenceStore {
  Future<PocketInboxDisplayOptions> read();
  Future<bool> write(PocketInboxDisplayOptions options);
}

/// Independent local-only native store. Never falls back to a Luna DB,
/// ordinary role's pin, the private archive, or a portable backup.
class MethodChannelPocketInboxPreferenceStore
    implements PocketInboxPreferenceStore {
  const MethodChannelPocketInboxPreferenceStore();

  static const channel = MethodChannel('com.luna.luna/perlica_inbox_display');

  @override
  Future<PocketInboxDisplayOptions> read() async {
    final raw = await channel.invokeMethod<Object?>('read', <String, Object?>{});
    if (raw is! Map || raw.length != 2 || raw['pinned'] is! bool ||
        raw['showActivity'] is! bool) {
      throw const FormatException('Invalid Pocket inbox metadata');
    }
    return PocketInboxDisplayOptions(
      pinned: raw['pinned'] as bool,
      showActivity: raw['showActivity'] as bool,
    );
  }

  @override
  Future<bool> write(PocketInboxDisplayOptions options) async {
    final raw = await channel.invokeMethod<Object?>('write', <String, Object?>{
      'pinned': options.pinned,
      'showActivity': options.showActivity,
    });
    return raw is Map && raw.length == 1 && raw['ok'] == true;
  }
}

/// Owned by the current Pocket controller, not by a list row or route. Only
/// explicit display actions write. In particular, reading a turn cannot change
/// either setting, and no timestamp is retained here.
class PocketInboxPreferences extends ChangeNotifier {
  PocketInboxPreferences({PocketInboxPreferenceStore? store})
    : _store = store ?? const MethodChannelPocketInboxPreferenceStore();

  static const scope = 'perlica.pocket';
  final PocketInboxPreferenceStore _store;
  PocketInboxDisplayOptions _options = const PocketInboxDisplayOptions();
  bool _ready = false;
  bool _busy = false;
  bool _disposed = false;
  bool _activityRevocationPending = false;

  bool get ready => !_disposed && _ready;
  bool get busy => !_disposed && _busy;
  bool get canChange => ready && !busy;
  bool get activityDisableUnconfirmed => ready && _activityRevocationPending;
  bool get canChangePin => canChange && !activityDisableUnconfirmed;
  bool get pinned => ready && _options.pinned;
  bool get showActivity => ready && !_activityRevocationPending && _options.showActivity;

  /// Safe defaults until a complete, valid native read. Concurrent reads and
  /// writes are never started. Read failure does not attempt a repair write.
  Future<void> initialize() async {
    if (_disposed || _ready || _busy) return;
    _busy = true;
    notifyListeners();
    try {
      final result = await _store.read();
      if (_disposed) return;
      _options = result;
      _ready = true;
      if (!result.showActivity) _activityRevocationPending = false;
    } catch (_) {
      if (!_disposed) _forgetUnconfirmed();
    } finally {
      if (!_disposed) {
        _busy = false;
        notifyListeners();
      }
    }
  }

  Future<bool> setPinned(bool value) => !canChangePin
      ? Future.value(false)
      : _write(PocketInboxDisplayOptions(
          pinned: value,
          showActivity: _options.showActivity,
        ));

  Future<bool> setShowActivity(bool value) => value && _activityRevocationPending
      ? Future.value(false)
      : _write(PocketInboxDisplayOptions(
          pinned: _options.pinned,
          showActivity: value,
        ));

  Future<bool> _write(PocketInboxDisplayOptions next) async {
    if (!canChange) return false;
    if (_options.pinned == next.pinned &&
        _options.showActivity == next.showActivity) return true;
    _busy = true;
    // A request to hide activity immediately stops that disclosure even while
    // the native setting update is pending. Enabling waits for confirmation.
    if (!next.showActivity && _options.showActivity) {
      _activityRevocationPending = true;
    }
    notifyListeners();
    try {
      final saved = await _store.write(next);
      if (_disposed) return false;
      if (!saved) {
        _forgetUnconfirmed();
        return false;
      }
      _options = next;
      _activityRevocationPending = false;
      return true;
    } catch (_) {
      if (!_disposed) _forgetUnconfirmed();
      return false;
    } finally {
      if (!_disposed) {
        _busy = false;
        notifyListeners();
      }
    }
  }

  void _forgetUnconfirmed() {
    // An unknown write result must not leave an old affirmative display grant
    // active. The settings hub offers an explicit re-read, never a replay.
    _ready = false;
    _options = const PocketInboxDisplayOptions();
  }

  @override
  void dispose() {
    _disposed = true;
    _forgetUnconfirmed();
    super.dispose();
  }
}

/// The only projection passed to the private chat's inbox row. Reads the
/// visible timestamps lazily, and only with all required display grants.
/// Pinning is a separate, independent display choice and implies no activity.
@immutable
class PocketChatListEntry {
  const PocketChatListEntry({this.isPinned = false, this.lastActivityAtMs});

  final bool isPinned;
  final int? lastActivityAtMs;

  static PocketChatListEntry project({
    required bool isCurrentOwner,
    required bool controllerReady,
    required bool historyEnabled,
    required PocketInboxPreferences? preferences,
    required Iterable<int> Function() visibleTimestamps,
  }) {
    if (!isCurrentOwner || preferences == null || !preferences.ready) {
      return const PocketChatListEntry();
    }
    int? latest;
    if (controllerReady && historyEnabled && preferences.showActivity) {
      for (final at in visibleTimestamps()) {
        // Keep absurd/malformed values out of the shared date formatter.
        if (at > 0 && at <= 253402300799999 && (latest == null || at > latest)) {
          latest = at;
        }
      }
    }
    return PocketChatListEntry(
      isPinned: preferences.pinned,
      lastActivityAtMs: latest,
    );
  }
}
