import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException, PlatformException;

enum PocketLocalReminderTemplate {
  checkIn('check_in', '打招呼', '嗨，过来和你打个招呼。'),
  rest('rest', '休息一下', '记得给自己留一点休息时间。'),
  water('water', '喝水', '如果方便，喝口水吧。');

  const PocketLocalReminderTemplate(this._wire, this.label, this.text);

  final String _wire;
  final String label;
  final String text;

  static PocketLocalReminderTemplate _decode(Object? wire) {
    for (final template in values) {
      if (template._wire == wire) return template;
    }
    throw const FormatException();
  }
}

enum PocketLocalReminderState { disabled, armed, delivered, missed, dismissed }

enum PocketLocalReminderMissedReason {
  expired,
  quietHours,
  tooEarly,
  rateLimited,
  interrupted,
}

enum PocketLocalReminderFailure {
  unsupported,
  invalidArguments,
  rateLimited,
  busy,
  storage,
  schedule,
  unconfirmed,
}

class PocketLocalReminderException implements Exception {
  const PocketLocalReminderException(this.failure);

  final PocketLocalReminderFailure failure;
}

/// Ephemeral UI data for the owner's dedicated chat, not a model reply, an
/// input to its context window, or an item in the chat's durable history.
typedef PocketLocalReminderProjection = ({
  String id,
  String text,
  DateTime triggeredAt,
});

class PocketLocalReminderStatus {
  const PocketLocalReminderStatus._({
    required this.state,
    required this.dueAt,
    required this.template,
    required this.notify,
    required this.item,
    required this.reason,
    required this.notificationAvailable,
    required this.nextAllowedAt,
  });

  final PocketLocalReminderState state;
  final DateTime? dueAt;
  final PocketLocalReminderTemplate? template;
  final bool notify;
  final PocketLocalReminderProjection? item;
  final PocketLocalReminderMissedReason? reason;
  final bool notificationAvailable;
  final DateTime? nextAllowedAt;
}

/// The dedicated Android reminder channel. It has no chat or network access.
class PocketLocalReminder {
  const PocketLocalReminder();

  static const _channel = MethodChannel('com.luna.luna/perlica_local_reminder');
  static const delayChoices = [4, 8, 24];
  static final _idPattern = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );

  Future<PocketLocalReminderStatus> status() => _request('status');

  /// Call only while the owner's dedicated chat route is current and resumed;
  /// check visibility again after awaiting. Repeated reads do not mark it read.
  Future<PocketLocalReminderProjection?> projection() async =>
      (await status()).item;

  /// Set exactly one reminder. [consent] is for the just-confirmed draft only.
  Future<PocketLocalReminderStatus> arm({
    required int delayHours,
    required PocketLocalReminderTemplate template,
    required bool notify,
    required bool consent,
  }) async {
    if (!consent || !delayChoices.contains(delayHours)) {
      throw const PocketLocalReminderException(
        PocketLocalReminderFailure.invalidArguments,
      );
    }
    return _request('arm', {
      'delayHours': delayHours,
      'template': template._wire,
      'notify': notify,
      'consent': true,
    });
  }

  /// Cancels future delivery and clears any current local item and notification.
  Future<PocketLocalReminderStatus> disable() => _request('disable');

  /// Removes only the delivered item matching this stable ID.
  Future<PocketLocalReminderStatus> dismiss(String id) async {
    if (!_isId(id)) {
      throw const PocketLocalReminderException(
        PocketLocalReminderFailure.invalidArguments,
      );
    }
    return _request('dismiss', {'id': id});
  }

  Future<PocketLocalReminderStatus> _request(
    String method, [
    Map<String, Object>? arguments,
  ]) async {
    try {
      final data = await _channel.invokeMapMethod<Object?, Object?>(
        method,
        arguments,
      );
      return _decode(data);
    } on MissingPluginException {
      throw const PocketLocalReminderException(
        PocketLocalReminderFailure.unsupported,
      );
    } on PlatformException catch (error) {
      throw PocketLocalReminderException(switch (error.code) {
        'unsupported' => PocketLocalReminderFailure.unsupported,
        'invalid_arguments' => PocketLocalReminderFailure.invalidArguments,
        'rate_limited' => PocketLocalReminderFailure.rateLimited,
        'busy' => PocketLocalReminderFailure.busy,
        'storage_error' => PocketLocalReminderFailure.storage,
        'schedule_error' => PocketLocalReminderFailure.schedule,
        _ => PocketLocalReminderFailure.unconfirmed,
      });
    } catch (_) {
      throw const PocketLocalReminderException(
        PocketLocalReminderFailure.unconfirmed,
      );
    }
  }

  static PocketLocalReminderStatus _decode(Map<Object?, Object?>? data) {
    const keys = {
      'schemaVersion',
      'state',
      'dueAtMs',
      'template',
      'notify',
      'item',
      'reason',
      'notificationAvailable',
      'nextAllowedAtMs',
    };
    if (data == null ||
        !_hasKeys(data, keys) ||
        data['schemaVersion'] is! int ||
        data['schemaVersion'] != 1) {
      throw const FormatException();
    }
    final notify = data['notify'];
    final available = data['notificationAvailable'];
    if (notify is! bool || available is! bool) throw const FormatException();

    final state = switch (data['state']) {
      'disabled' => PocketLocalReminderState.disabled,
      'armed' => PocketLocalReminderState.armed,
      'delivered' => PocketLocalReminderState.delivered,
      'missed' => PocketLocalReminderState.missed,
      'dismissed' => PocketLocalReminderState.dismissed,
      _ => throw const FormatException(),
    };
    final dueAt = _optionalTime(data['dueAtMs']);
    final rawTemplate = data['template'];
    final template = rawTemplate == null
        ? null
        : PocketLocalReminderTemplate._decode(rawTemplate);
    final rawReason = data['reason'];
    final reason = switch (rawReason) {
      null => null,
      'expired' => PocketLocalReminderMissedReason.expired,
      'quiet_hours' => PocketLocalReminderMissedReason.quietHours,
      'too_early' => PocketLocalReminderMissedReason.tooEarly,
      'rate_limited' => PocketLocalReminderMissedReason.rateLimited,
      'interrupted' => PocketLocalReminderMissedReason.interrupted,
      _ => throw const FormatException(),
    };
    final rawItem = data['item'];
    final disabled = state == PocketLocalReminderState.disabled;
    final invalidPlan = disabled
        ? dueAt != null || template != null || notify
        : dueAt == null || template == null;
    if (invalidPlan ||
        (state == PocketLocalReminderState.missed) != (reason != null) ||
        (state == PocketLocalReminderState.delivered) != (rawItem != null)) {
      throw const FormatException();
    }
    return PocketLocalReminderStatus._(
      state: state,
      dueAt: dueAt,
      template: template,
      notify: notify,
      item: rawItem == null ? null : _decodeItem(rawItem, template!, dueAt!),
      reason: reason,
      notificationAvailable: available,
      nextAllowedAt: _optionalTime(data['nextAllowedAtMs']),
    );
  }

  static PocketLocalReminderProjection _decodeItem(
    Object raw,
    PocketLocalReminderTemplate template,
    DateTime dueAt,
  ) {
    if (raw is! Map<Object?, Object?> ||
        !_hasKeys(raw, {'id', 'template', 'text', 'deliveredAtMs', 'source'}) ||
        raw['source'] != 'local_reminder' ||
        raw['template'] != template._wire ||
        raw['text'] != template.text) {
      throw const FormatException();
    }
    final id = raw['id'];
    final triggeredAt = _optionalTime(raw['deliveredAtMs']);
    if (id is! String ||
        !_isId(id) ||
        triggeredAt == null ||
        triggeredAt.isBefore(dueAt) ||
        triggeredAt.difference(dueAt) > const Duration(hours: 2)) {
      throw const FormatException();
    }
    return (id: id, text: template.text, triggeredAt: triggeredAt);
  }

  static bool _isId(String id) => id.length == 36 && _idPattern.hasMatch(id);

  static bool _hasKeys(Map<Object?, Object?> map, Set<String> keys) =>
      map.length == keys.length && keys.every(map.containsKey);

  static DateTime? _optionalTime(Object? value) {
    if (value == null) return null;
    if (value is! int || value <= 0 || value > 8640000000000000) {
      throw const FormatException();
    }
    return DateTime.fromMillisecondsSinceEpoch(value, isUtc: true);
  }
}
