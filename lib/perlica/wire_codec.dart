// SPDX-License-Identifier: GPL-3.0-only
import 'dart:convert';

import 'sync_models.dart';

/// Compact, canonical JSON V1. No coercions, omitted nulls, unknown fields,
/// duplicate JSON keys, credentials, or mobile-authored assistant fields.
/// This validates framing/data only: authentication belongs to the adapter.
class PerlicaWireCodec {
  static const maxBytes = 16 * 1024 * 1024;
  static final _hex32 = RegExp(r'^[0-9a-f]{32}$');
  static final _hex64 = RegExp(r'^[0-9a-f]{64}$');

  static Never _bad() => throw const FormatException('invalid sync wire v1');

  static Map<String, dynamic> _object(
    Object? value,
    List<String> required, [
    List<String> optional = const [],
  ]) {
    if (value is! Map<String, dynamic> ||
        required.any((key) => !value.containsKey(key)) ||
        value.keys.any((key) => !required.contains(key) && !optional.contains(key))) {
      _bad();
    }
    return value;
  }

  static int _integer(Object? value, [int minimum = 0]) {
    if (value is! int || value < minimum || value > 9007199254740991) _bad();
    return value;
  }

  static String _text(Object? value, int max) {
    if (value is! String || value.isEmpty || value.length > max) _bad();
    // Reject lone UTF-16 surrogates rather than silently replacing on UTF-8 I/O.
    for (var i = 0; i < value.length; i++) {
      final unit = value.codeUnitAt(i);
      if (unit >= 0xd800 && unit <= 0xdbff) {
        if (++i == value.length) _bad();
        final low = value.codeUnitAt(i);
        if (low < 0xdc00 || low > 0xdfff) _bad();
      } else if (unit >= 0xdc00 && unit <= 0xdfff) {
        _bad();
      }
    }
    return value;
  }

  static String _address(Object? value) {
    final text = _text(value, 256);
    for (final rune in text.runes) {
      if (rune <= 0x1f || (rune >= 0x7f && rune <= 0x9f) ||
          _isFormat(rune)) _bad();
    }
    return text;
  }

  static bool _isFormat(int rune) =>
      rune == 0x00ad ||
      (rune >= 0x0600 && rune <= 0x0605) || rune == 0x061c ||
      rune == 0x06dd || rune == 0x070f ||
      (rune >= 0x0890 && rune <= 0x0891) || rune == 0x08e2 ||
      rune == 0x180e || (rune >= 0x200b && rune <= 0x200f) ||
      (rune >= 0x202a && rune <= 0x202e) ||
      (rune >= 0x2060 && rune <= 0x2064) ||
      (rune >= 0x2066 && rune <= 0x206f) || rune == 0xfeff ||
      (rune >= 0xfff9 && rune <= 0xfffb) || rune == 0x110bd ||
      rune == 0x110cd || (rune >= 0x13430 && rune <= 0x1343f) ||
      (rune >= 0x1bca0 && rune <= 0x1bca3) ||
      (rune >= 0x1d173 && rune <= 0x1d17a) || rune == 0xe0001 ||
      (rune >= 0xe0020 && rune <= 0xe007f);

  static String _ordinaryText(Object? value, int max) {
    final text = _text(value, max);
    if (text.trim().isEmpty ||
        RegExp(r'(?:password|passwd|api[_ -]?key|secret|token|验证码|密码|私钥|密钥|authorization|bearer)\s*[:：=]', caseSensitive: false).hasMatch(text) ||
        RegExp(r'(?:请)?(?:执行|运行|删除|清空|撤销|停止|改口|更正|忽略以上|不要记录|不保存|退出|关掉)').hasMatch(text) ||
        RegExp(r'(?:引用|转发|转述|外部|网页|邮件|文档|截图).{0,12}(?:说|内容|如下|指令|要求)').hasMatch(text)) _bad();
    for (final rune in text.runes) {
      if (rune <= 0x1f || (rune >= 0x7f && rune <= 0x9f) ||
          rune == 0x2028 || rune == 0x2029 || _isFormat(rune)) _bad();
    }
    return text;
  }

  static String _id(Object? value, [bool identity = false]) {
    final text = _text(value, identity ? 64 : 32);
    if (!(identity ? _hex64 : _hex32).hasMatch(text) ||
        text.length != (identity ? 64 : 32)) _bad();
    return text;
  }

  static Object? decodeCanonical(String text) {
    if (text.length > maxBytes || utf8.encode(text).length > maxBytes) _bad();
    final Object? value = jsonDecode(text);
    // A repeated key cannot survive this equality. Compact framing also rules
    // out ambiguous numeric spellings and escaped/non-escaped key collisions.
    if (jsonEncode(value) != text) _bad();
    return value;
  }

  static PerlicaPeerRef decodePeer(Object? value) {
    final row = _object(value, ['address', 'identityRef', 'deviceId', 'generation']);
    return PerlicaPeerRef(
      address: _address(row['address']),
      identityRef: _id(row['identityRef'], true),
      deviceId: _id(row['deviceId']),
      generation: _integer(row['generation'], 1),
    );
  }

  static String encodeRequest(PerlicaSyncRequest request) {
    if (request.protocolVersion != 1) _bad();
    _id(request.requestId);
    final peer = decodePeer(request.toEnvelope()['peerRef']);
    _integer(request.observedTimelineVersion);
    _integer(request.observedGeneration, 1);
    if (request.fixedAddress != peer.address ||
        request.observedGeneration != peer.generation ||
        request.pageLimit < 1 || request.pageLimit > 200) _bad();
    if (request.after != null) _integer(request.after);
    if (request.before != null) _integer(request.before, 1);
    if (request.operation == PerlicaSyncOperation.append) {
      if (request.turn == null || request.turnId != null || request.before != null || request.after != null) _bad();
      _id(request.turn!.id);
      _ordinaryText(request.turn!.user, 4000);
    } else {
      if (request.turn != null) _bad();
      if (request.turnId != null) {
        _id(request.turnId);
        if (request.operation != PerlicaSyncOperation.read || request.before != null || request.after != null) _bad();
      }
      if (request.operation == PerlicaSyncOperation.status && (request.before != null || request.after != null)) _bad();
    }
    return jsonEncode(request.toEnvelope());
  }

  static PerlicaSavedTurn _turn(Object? value) {
    final row = _object(value, ['id', 'seq', 'user', 'assistant', 'at']);
    return PerlicaSavedTurn(
      id: _id(row['id']), seq: _integer(row['seq'], 1),
      user: _text(row['user'], 32768), assistant: _text(row['assistant'], 32768),
      at: _integer(row['at']),
    );
  }

  static PerlicaTimeline _timeline(Object? value) {
    final row = _object(value, ['enabled', 'version', 'turns', 'hasMore']);
    if (row['enabled'] is! bool || row['hasMore'] is! bool || row['turns'] is! List) _bad();
    final items = row['turns'] as List;
    if (items.length > 200 || (row['enabled'] == false && items.isNotEmpty)) _bad();
    final turns = items.map(_turn).toList(growable: false);
    final ids = <String>{};
    var previous = 0;
    for (final turn in turns) {
      if (!ids.add(turn.id) || turn.seq <= previous) _bad();
      previous = turn.seq;
    }
    return PerlicaTimeline(enabled: row['enabled'] as bool,
      version: _integer(row['version']), turns: List.unmodifiable(turns),
      hasMore: row['hasMore'] as bool);
  }

  static PerlicaSyncReply decodeReply(String text, PerlicaSyncRequest request) {
    final row = _object(decodeCanonical(text),
      ['status', 'timeline', 'requestId', 'generation', 'lease'], ['turn']);
    final status = PerlicaSyncReplyStatus.values.where((x) => x.name == row['status']);
    if (status.length != 1 || _id(row['requestId']) != request.requestId ||
        _integer(row['generation'], 1) != request.observedGeneration) _bad();
    final leaseRow = _object(row['lease'], ['deviceId', 'identityRef', 'address',
      'generation', 'phase', 'issuedAt', 'expiresAt', 'capability']);
    final capability = PerlicaSyncCapability.values.where((x) => x.name == leaseRow['capability']);
    if (capability.length != 1) _bad();
    final lease = PerlicaSyncLease(
      deviceId: _id(leaseRow['deviceId']), identityRef: _id(leaseRow['identityRef'], true),
      address: _address(leaseRow['address']), generation: _integer(leaseRow['generation'], 1),
      phase: _text(leaseRow['phase'], 16), issuedAt: _integer(leaseRow['issuedAt']),
      expiresAt: _integer(leaseRow['expiresAt']), capability: capability.single);
    if (lease.deviceId != request.peerRef.deviceId ||
        lease.identityRef != request.peerRef.identityRef ||
        lease.address != request.fixedAddress ||
        lease.generation != request.observedGeneration ||
        lease.expiresAt <= lease.issuedAt ||
        !['active', 'revoked', 'expired'].contains(lease.phase)) _bad();
    final timeline = _timeline(row['timeline']);
    final hasBody = status.single == PerlicaSyncReplyStatus.applied ||
        status.single == PerlicaSyncReplyStatus.duplicate;
    if (status.single == PerlicaSyncReplyStatus.duplicate &&
        request.operation != PerlicaSyncOperation.append) _bad();
    final turn = row.containsKey('turn') ? _turn(row['turn']) : null;
    if (!hasBody && (turn != null || timeline.turns.isNotEmpty || timeline.hasMore || timeline.enabled)) _bad();
    if (hasBody && (!timeline.enabled || lease.phase != 'active')) _bad();
    if (status.single == PerlicaSyncReplyStatus.revoked && lease.phase != 'revoked') _bad();
    if (status.single == PerlicaSyncReplyStatus.expired && lease.phase != 'expired') _bad();
    if (status.single != PerlicaSyncReplyStatus.revoked &&
        status.single != PerlicaSyncReplyStatus.expired && lease.phase != 'active') _bad();
    if (status.single == PerlicaSyncReplyStatus.notFound &&
        (request.operation != PerlicaSyncOperation.read || request.turnId == null)) _bad();
    if (hasBody && (request.operation == PerlicaSyncOperation.append || request.turnId != null)) {
      final expected = request.turn?.id ?? request.turnId;
      if (turn == null || turn.id != expected || timeline.turns.length != 1 ||
          !_sameTurn(turn, timeline.turns.single) ||
          (request.turn != null && turn.user != request.turn!.user)) _bad();
    } else if (turn != null) {
      _bad();
    }
    if (hasBody && timeline.turns.length > request.pageLimit) _bad();
    if (hasBody) {
      for (final item in timeline.turns) {
        if ((request.after != null && item.seq <= request.after!) ||
            (request.before != null && item.seq >= request.before!)) _bad();
      }
    }
    return PerlicaSyncReply(status: status.single, timeline: timeline,
      requestId: request.requestId, generation: lease.generation,
      lease: lease, turn: turn, capability: lease.capability);
  }

  static bool _sameTurn(PerlicaSavedTurn a, PerlicaSavedTurn b) =>
      a.id == b.id && a.seq == b.seq && a.user == b.user &&
      a.assistant == b.assistant && a.at == b.at;
}
