// SPDX-License-Identifier: GPL-3.0-only
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/sync_models.dart';
import 'package:luna/perlica/wire_codec.dart';

void main() {
  const peer = PerlicaPeerRef(
    address: 'synthetic://loopback',
    identityRef: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
    generation: 1,
  );
  PerlicaSyncRequest request({
    PerlicaSyncOperation operation = PerlicaSyncOperation.read,
    String id = '0123456789abcdef0123456789abcdef',
    int version = 2,
    PerlicaAppendTurn? turn,
    String? turnId,
  }) => PerlicaSyncRequest(
    protocolVersion: 1,
    requestId: id,
    peerRef: peer,
    observedTimelineVersion: version,
    operation: operation,
    pageLimit: 40,
    turn: turn,
    turnId: turnId,
    fixedAddress: peer.address,
    observedGeneration: peer.generation,
  );

  test('encodes exact v1 field order and explicit nullable members', () {
    final encoded = PerlicaWireCodec.encodeRequest(request());
    expect(encoded, '{"protocolVersion":1,"requestId":"0123456789abcdef0123456789abcdef",'
      '"peerRef":{"address":"synthetic://loopback","identityRef":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",'
      '"deviceId":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","generation":1},"observedTimelineVersion":2,'
      '"after":null,"before":null,"pageLimit":40,"operation":"read",'
      '"turn":null,"turnId":null,"fixedAddress":"synthetic://loopback","observedGeneration":1}');
  });

  test('strictly decodes a real authority-shaped singleton reply', () {
    final req = request(operation: PerlicaSyncOperation.append,
      turn: const PerlicaAppendTurn(id: '0123456789abcdef0123456789abcdef', user: 'ordinary synthetic message'));
    const saved = PerlicaSavedTurn(id: '0123456789abcdef0123456789abcdef', seq: 8,
      user: 'ordinary synthetic message', assistant: 'synthetic host answer', at: 12345);
    final text = '{"status":"applied","requestId":"0123456789abcdef0123456789abcdef",'
      '"generation":1,"lease":{"deviceId":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","identityRef":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",'
      '"address":"synthetic://loopback","generation":1,"phase":"active","issuedAt":1,'
      '"expiresAt":99999,"capability":"chatOnly"},"turn":{"id":"${saved.id}","seq":8,'
      '"user":"${saved.user}","assistant":"${saved.assistant}","at":12345},'
      '"timeline":{"enabled":true,"version":3,"turns":[{"id":"${saved.id}","seq":8,'
      '"user":"${saved.user}","assistant":"${saved.assistant}","at":12345}],"hasMore":false}}';
    final reply = PerlicaWireCodec.decodeReply(text, req);
    expect(reply.status, PerlicaSyncReplyStatus.applied);
    expect(reply.turn?.assistant, saved.assistant);
    expect(reply.timeline.turns.length, 1);
    expect(reply.timeline.turns.single.id, saved.id);
    expect(reply.timeline.turns.single.seq, saved.seq);
    expect(reply.timeline.turns.single.user, saved.user);
    expect(reply.timeline.turns.single.assistant, saved.assistant);
    expect(reply.timeline.turns.single.at, saved.at);
  });

  test('rejects key reordering, unknown fields, foreign generation and bad singleton', () {
    final req = request();
    const ordered = '{"protocolVersion":1,"requestId":"0123456789abcdef0123456789abcdef",'
      '"peerRef":{"address":"synthetic://loopback","identityRef":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",'
      '"deviceId":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","generation":1},"observedTimelineVersion":2,'
      '"after":null,"before":null,"pageLimit":40,"operation":"read","turn":null,"turnId":null,'
      '"fixedAddress":"synthetic://loopback","observedGeneration":1}';
    final validReply = '{"status":"applied","requestId":"0123456789abcdef0123456789abcdef","generation":1,'
      '"lease":{"deviceId":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","identityRef":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","address":"synthetic://loopback",'
      '"generation":1,"phase":"active","issuedAt":1,"expiresAt":99999,"capability":"chatOnly"},'
      '"timeline":{"enabled":true,"version":2,"turns":[],"hasMore":false}}';
    expect(() => PerlicaWireCodec.decodeReply(validReply.replaceFirst('"status":"applied",', ''), req),
      throwsFormatException);
    expect(() => PerlicaWireCodec.decodeReply(validReply.replaceFirst('"status":"applied",',
      '"unexpected":0,"status":"applied",'), req), throwsFormatException);
    expect(() => PerlicaWireCodec.decodeReply(
      '{"status":"applied","requestId":"0123456789abcdef0123456789abcdef","generation":1,'
      '"lease":{"deviceId":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","identityRef":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","address":"synthetic://loopback",'
      '"generation":2,"phase":"active","issuedAt":1,"expiresAt":99999,"capability":"chatOnly"},'
      '"timeline":{"enabled":true,"version":2,"turns":[],"hasMore":false}}', req), throwsFormatException);
    final byId = request(turnId: '0123456789abcdef0123456789abcdef');
    expect(() => PerlicaWireCodec.decodeReply(
      '{"status":"applied","requestId":"0123456789abcdef0123456789abcdef","generation":1,'
      '"lease":{"deviceId":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","identityRef":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",'
      '"address":"synthetic://loopback","generation":1,"phase":"active","issuedAt":1,"expiresAt":99999,"capability":"chatOnly"},'
      '"turn":{"id":"0123456789abcdef0123456789abcdef","seq":8,"user":"q","assistant":"a","at":9},'
      '"timeline":{"enabled":true,"version":2,"turns":[],"hasMore":false}}', byId), throwsFormatException);
  });
}
