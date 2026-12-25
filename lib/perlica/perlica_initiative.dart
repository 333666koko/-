// SPDX-License-Identifier: GPL-3.0-only
import 'dart:async';

import 'package:flutter/services.dart';

enum PerlicaInitiativeMode { chat, organize, calendar }

enum PerlicaInitiativeState {
  idle,
  armed,
  requesting,
  presented,
  silent,
  stopped,
  failed,
  calendarConfirming,
  calendarDone,
  calendarUnknown,
}

enum PerlicaInitiativeStopReason {
  cancelled,
  activity,
  background,
  focusLost,
  routeChanged,
  busy,
  listChanged,
  expired,
  night,
  timeDrift,
  disconnected,
  otherInput,
}

typedef PerlicaTimerCancel = void Function();
typedef PerlicaSchedule = PerlicaTimerCancel Function(
  Duration duration,
  void Function() callback,
);

class InitiativePresentation {
  const InitiativePresentation({
    required this.mode,
    required this.sourceHeader,
    required this.text,
    required this.saved,
    this.calendarBegin,
    this.calendarEnd,
  });

  final PerlicaInitiativeMode mode;
  final String sourceHeader;
  final String text;
  final bool saved;
  final DateTime? calendarBegin;
  final DateTime? calendarEnd;
}

/// A one-shot foreground invitation bound to an explicitly selected live V3 row.
/// It does not store a choice, execute model text, or retry uncertain requests.
class PerlicaInitiativeController {
  PerlicaInitiativeController({
    required Future<String> Function(int number, String fixedPrompt) turn,
    MethodChannel? calendarChannel,
    DateTime Function()? now,
    bool Function()? nightNow,
    PerlicaSchedule? schedule,
  }) : _turn = turn,
       _calendar = calendarChannel ?? const MethodChannel(_calendarChannelName),
       _now = now ?? DateTime.now,
       _nightNow = nightNow ?? (() => false),
       _schedule = schedule ?? _defaultSchedule;

  static const String _calendarChannelName = 'org.perlica.lunafull/calendar';
  static const MethodChannel calendarChannel = MethodChannel(
    _calendarChannelName,
  );
  static const String calendarTitle = '专注时间';

  final Future<String> Function(int number, String fixedPrompt) _turn;
  final MethodChannel _calendar;
  final DateTime Function() _now;
  final bool Function() _nightNow;
  final PerlicaSchedule _schedule;
  PerlicaTimerCancel? _cancelTimer;
  int _generation = 0;
  bool _spent = false;
  bool _calendarSpent = false;
  String? _connectionId;
  int? _number;
  DateTime? _expiresAt;
  DateTime? _calendarPresentedAt;
  DateTime? _lastObservedAt;
  PerlicaInitiativeMode? _mode;
  InitiativePresentation? presentation;
  PerlicaInitiativeState state = PerlicaInitiativeState.idle;
  PerlicaInitiativeStopReason? stopReason;
  void Function()? onChanged;

  static PerlicaTimerCancel _defaultSchedule(
    Duration duration,
    void Function() callback,
  ) {
    final timer = Timer(duration, callback);
    return timer.cancel;
  }

  static String promptFor(PerlicaInitiativeMode mode) => switch (mode) {
    PerlicaInitiativeMode.chat =>
      '围绕本人刚选中的这项，给本人一句自然、简短、轻松的开场，只问一个问题。若不适合开口，请只答暂不打扰',
    PerlicaInitiativeMode.organize => '围绕本人刚选中的这项，提出一条标明来源的未入档想法；同时审视相关反馈和当前方案，主动指出可能矛盾，并说明依据与不足。把推断明确标成建议。若不适合开口，请只答暂不打扰',
    PerlicaInitiativeMode.calendar =>
      '围绕本人刚选中的这项，提出专注时间日历草稿建议，并说明时间需要本人核对。若不适合开口，请只答暂不打扰',
  };

  bool arm({
    required int number,
    required DateTime expiresAt,
    required String connectionId,
    required PerlicaInitiativeMode mode,
    required int idleSeconds,
    required bool verified,
    required bool connected,
    required bool foreground,
    required bool selected,
    required bool busy,
    required bool night,
  }) {
    if (_spent ||
        state != PerlicaInitiativeState.idle ||
        !verified ||
        !connected ||
        !foreground ||
        !selected ||
        busy ||
        night ||
        _nightNow() ||
        number < 1 ||
        !const {15, 30, 60}.contains(idleSeconds) ||
        !_now().isBefore(expiresAt)) {
      return false;
    }
    _number = number;
    _expiresAt = expiresAt;
    _lastObservedAt = _now();
    _connectionId = connectionId;
    _mode = mode;
    state = PerlicaInitiativeState.armed;
    final generation = ++_generation;
    _cancelTimer = _schedule(Duration(seconds: idleSeconds), () {
      if (generation != _generation || state != PerlicaInitiativeState.armed)
        return;
      unawaited(_fire(generation));
    });
    onChanged?.call();
    return true;
  }

  /// Any activity or lifecycle invalidation consumes this one-shot attempt.
  void invalidate(PerlicaInitiativeStopReason reason) {
    if (state == PerlicaInitiativeState.idle ||
        state == PerlicaInitiativeState.stopped)
      return;
    _generation++;
    _cancelTimer?.call();
    _cancelTimer = null;
    stopReason = reason;
    state = PerlicaInitiativeState.stopped;
    _spent = true;
    presentation = null;
    _calendarPresentedAt = null;
    _lastObservedAt = null;
    onChanged?.call();
  }

  /// Clears a displayed or pending result without making a transport call.
  void dismiss() => invalidate(PerlicaInitiativeStopReason.otherInput);

  Future<void> _fire(int generation) async {
    final number = _number;
    final expiry = _expiresAt;
    final connection = _connectionId;
    final mode = _mode;
    if (number == null ||
        expiry == null ||
        connection == null ||
        mode == null ||
        generation != _generation ||
        state != PerlicaInitiativeState.armed)
      return;
    if (!_now().isBefore(expiry)) {
      invalidate(PerlicaInitiativeStopReason.expired);
      return;
    }
    if (_nightNow()) {
      invalidate(PerlicaInitiativeStopReason.night);
      return;
    }
    _spent = true;
    state = PerlicaInitiativeState.requesting;
    onChanged?.call();
    try {
      // The transport callback is captured for this exact connection at arm time.
      final answer = await _turn(number, promptFor(mode));
      if (generation != _generation ||
          state != PerlicaInitiativeState.requesting ||
          connection != _connectionId ||
          _nightNow() ||
          !_now().isBefore(expiry)) {
        if (state == PerlicaInitiativeState.requesting) {
          state = PerlicaInitiativeState.stopped;
          stopReason = _nightNow()
              ? PerlicaInitiativeStopReason.night
              : PerlicaInitiativeStopReason.expired;
          onChanged?.call();
        }
        return;
      }
      if (answer.trim() == '暂不打扰') {
        state = PerlicaInitiativeState.silent;
        presentation = null;
      } else if (answer.trim().isEmpty) {
        state = PerlicaInitiativeState.failed;
      } else {
        final source = '来源：接着 $number（本次列表）';
        final calendarBegin = mode == PerlicaInitiativeMode.calendar
            ? DateTime(_now().year, _now().month, _now().day, _now().hour + 1)
            : null;
        _calendarPresentedAt = calendarBegin;
        _lastObservedAt = _now();
        presentation = InitiativePresentation(
          mode: mode,
          sourceHeader: source,
          text: answer.trim(),
          saved: false,
          calendarBegin: calendarBegin,
          calendarEnd: calendarBegin?.add(const Duration(minutes: 30)),
        );
        state = PerlicaInitiativeState.presented;
      }
      onChanged?.call();
    } catch (_) {
      if (generation == _generation &&
          state == PerlicaInitiativeState.requesting) {
        state = PerlicaInitiativeState.failed;
        presentation = null;
        onChanged?.call();
      }
    }
  }

  /// First explicit user tap: moves to a confirmation state, never invokes native UI.
  bool beginCalendarConfirmation() {
    if (state != PerlicaInitiativeState.presented ||
        presentation?.mode != PerlicaInitiativeMode.calendar ||
        _calendarSpent)
      return false;
    if (_expiresAt == null || !_now().isBefore(_expiresAt!) || _nightNow()) {
      state = PerlicaInitiativeState.stopped;
      stopReason = _nightNow()
          ? PerlicaInitiativeStopReason.night
          : PerlicaInitiativeStopReason.expired;
      presentation = null;
      onChanged?.call();
      return false;
    }
    state = PerlicaInitiativeState.calendarConfirming;
    onChanged?.call();
    return true;
  }

  /// Call only after a separate explicit confirmation. Unknown outcomes are terminal.
  Future<bool> confirmCalendarDraft() async {
    if (state != PerlicaInitiativeState.calendarConfirming || _calendarSpent)
      return false;
    final now = _now();
    final shownBegin = presentation?.calendarBegin;
    final shownEnd = presentation?.calendarEnd;
    final currentWindow = DateTime(now.year, now.month, now.day, now.hour + 1);
    final clockWentBack =
        _lastObservedAt != null && now.isBefore(_lastObservedAt!);
    _lastObservedAt = now;
    if (shownBegin == null ||
        shownEnd == null ||
        _calendarPresentedAt != shownBegin ||
        !_now().isBefore(
          _expiresAt ?? DateTime.fromMillisecondsSinceEpoch(0),
        ) ||
        _nightNow() ||
        currentWindow != shownBegin ||
        shownEnd != shownBegin.add(const Duration(minutes: 30)) ||
        clockWentBack) {
      state = PerlicaInitiativeState.stopped;
      stopReason = _nightNow()
          ? PerlicaInitiativeStopReason.night
          : (!_now().isBefore(
                  _expiresAt ?? DateTime.fromMillisecondsSinceEpoch(0),
                )
                ? PerlicaInitiativeStopReason.expired
                : PerlicaInitiativeStopReason.timeDrift);
      presentation = null;
      onChanged?.call();
      return false;
    }
    _calendarSpent = true;
    state = PerlicaInitiativeState.calendarUnknown;
    onChanged?.call();
    final begin = shownBegin;
    final end = shownEnd;
    try {
      final result = await _calendar.invokeMethod<bool>(
        'draft',
        <String, Object>{
          'beginMs': begin.millisecondsSinceEpoch,
          'endMs': end.millisecondsSinceEpoch,
        },
      );
      if (result == true) {
        state = PerlicaInitiativeState.calendarDone;
        onChanged?.call();
        return true;
      }
    } catch (_) {
      // No retry: native result may be unknown after an exception.
    }
    state = PerlicaInitiativeState.calendarUnknown;
    onChanged?.call();
    return false;
  }

  void dispose() {
    _generation++;
    _cancelTimer?.call();
    _cancelTimer = null;
    presentation = null;
    _calendarPresentedAt = null;
    _lastObservedAt = null;
    onChanged = null;
  }
}
