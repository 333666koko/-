// SPDX-License-Identifier: GPL-3.0-only
/// Data-only model for the isolated Perlica R1 sync prototype.
/// Pairing secrets and message drafts intentionally have no fields here.

const perlicaSyncMaxInteger = 9007199254740991;
final _id32 = RegExp(r'^[0-9a-f]{32}$');
final _id64 = RegExp(r'^[0-9a-f]{64}$');

bool isPerlicaSyncId(String value) => value.length == 32 && _id32.hasMatch(value);
bool isPerlicaSyncInteger(int value) =>
    value >= 0 && value <= perlicaSyncMaxInteger;

enum PerlicaSyncStatus { unpaired, connected, offline, revoked, expired }

/// A display/operation capability, not a credential.
enum PerlicaSyncCapability { readOnly, chatOnly }

enum PerlicaSyncOperation { status, read, append }

enum PerlicaSyncReplyStatus {
  applied,
  duplicate,
  stale,
  revoked,
  expired,
  unknown,
  conflict,
  notFound,
}

class PerlicaPeerRef {
  const PerlicaPeerRef({
    required this.address,
    required this.identityRef,
    required this.deviceId,
    this.generation = 0,
  });

  /// Stable destination label/address only. Never embed a password or token.
  final String address;
  final String identityRef;
  final String deviceId;
  final int generation;

  bool get isValid =>
      address.trim().isNotEmpty &&
      address.length <= 256 &&
      identityRef.length == 64 &&
      _id64.hasMatch(identityRef) &&
      isPerlicaSyncId(deviceId) &&
      generation > 0 &&
      isPerlicaSyncInteger(generation);

  bool sameBinding(PerlicaPeerRef other) =>
      address == other.address &&
      identityRef == other.identityRef &&
      deviceId == other.deviceId;
}

/// Offline short lease returned by the trusted host. It contains no secret.
class PerlicaSyncLease {
  const PerlicaSyncLease({
    required this.deviceId,
    required this.identityRef,
    required this.address,
    required this.generation,
    required this.phase,
    required this.issuedAt,
    required this.expiresAt,
    required this.capability,
  });

  final String deviceId;
  final String identityRef;
  final String address;
  final int generation;
  final String phase;
  final int issuedAt;
  final int expiresAt;
  final PerlicaSyncCapability capability;
}

class PerlicaSavedTurn {
  const PerlicaSavedTurn({
    required this.id,
    required this.seq,
    required this.user,
    required this.assistant,
    required this.at,
  });

  final String id;
  final int seq;
  final String user;
  final String assistant;
  final int at;
}

class PerlicaTimeline {
  const PerlicaTimeline({
    required this.enabled,
    required this.version,
    required this.turns,
    required this.hasMore,
  });

  final bool enabled;
  final int version;
  final List<PerlicaSavedTurn> turns;
  final bool hasMore;

  static const empty = PerlicaTimeline(
    enabled: false,
    version: 0,
    turns: <PerlicaSavedTurn>[],
    hasMore: false,
  );
}

class PerlicaSyncSnapshot {
  const PerlicaSyncSnapshot({
    required this.status,
    required this.capability,
    required this.timeline,
  });

  final PerlicaSyncStatus status;
  final PerlicaSyncCapability capability;
  final PerlicaTimeline timeline;
}

/// User text explicitly confirmed for sending. The host generates and commits
/// the assistant response; mobile never supplies that response.
class PerlicaConfirmedTurn {
  const PerlicaConfirmedTurn({
    required this.id,
    required this.user,
    required this.observedTimelineVersion,
  });

  final String id;
  final String user;
  final int observedTimelineVersion;
}

class PerlicaAppendTurn {
  const PerlicaAppendTurn({required this.id, required this.user});
  final String id;
  final String user;
}

class PerlicaSyncRequest {
  const PerlicaSyncRequest({
    required this.protocolVersion,
    required this.requestId,
    required this.peerRef,
    required this.observedTimelineVersion,
    required this.operation,
    this.after,
    this.before,
    this.pageLimit = 40,
    this.turn,
    this.turnId,
    required this.fixedAddress,
    required this.observedGeneration,
  });

  final int protocolVersion;
  final String requestId;
  final PerlicaPeerRef peerRef;
  final int observedTimelineVersion;
  final PerlicaSyncOperation operation;
  final int? after;
  final int? before;
  final int pageLimit;
  final PerlicaAppendTurn? turn;
  final String? turnId;
  final String fixedAddress;
  final int observedGeneration;

  /// V1 authority verifies the exact JSON text signed by the trusted adapter.
  /// Keep key order and explicit nulls aligned with the Node bridge.
  Map<String, Object?> toEnvelope() => {
    'protocolVersion': protocolVersion,
    'requestId': requestId,
    'peerRef': <String, Object?>{
      'address': peerRef.address,
      'identityRef': peerRef.identityRef,
      'deviceId': peerRef.deviceId,
      'generation': peerRef.generation,
    },
    'observedTimelineVersion': observedTimelineVersion,
    'after': after,
    'before': before,
    'pageLimit': pageLimit,
    'operation': operation.name,
    'turn': turn == null
        ? null
        : <String, Object?>{'id': turn!.id, 'user': turn!.user},
    'turnId': turnId,
    'fixedAddress': fixedAddress,
    'observedGeneration': observedGeneration,
  };
}

class PerlicaSyncReply {
  const PerlicaSyncReply({
    required this.status,
    required this.timeline,
    this.requestId,
    this.generation,
    PerlicaSyncCapability? capability,
    this.leaseValid = true,
    this.lease,
    this.turn,
  }) : _capability = capability;

  final PerlicaSyncReplyStatus status;
  final PerlicaTimeline timeline;
  /// Device adapter validates this against the sent envelope before merge.
  final String? requestId;
  final int? generation;
  final PerlicaSyncCapability? _capability;
  PerlicaSyncCapability get capability =>
      _capability ?? lease?.capability ?? PerlicaSyncCapability.readOnly;
  final bool leaseValid;
  final PerlicaSyncLease? lease;
  /// Present only for a definitive append/read-by-ID; host-authored content.
  final PerlicaSavedTurn? turn;
}
