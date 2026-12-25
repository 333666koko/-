// SPDX-License-Identifier: GPL-3.0-only
import 'sync_models.dart';
import 'sync_protocol.dart';
import 'wire_codec.dart';

typedef PerlicaWireExchange = Future<String> Function(String envelope);

/// Data adapter only. It opens no sockets, has no retry loop, does not create
/// signatures, and cannot obtain host/device credentials. QA injects stdio.
class PerlicaWireProtocol implements PerlicaSyncProtocol {
  PerlicaWireProtocol({required PerlicaWireExchange exchange}) : _exchange = exchange;
  final PerlicaWireExchange _exchange;

  @override
  Future<PerlicaSyncReply> exchange(PerlicaSyncRequest request) async {
    final envelope = PerlicaWireCodec.encodeRequest(request);
    final reply = await _exchange(envelope);
    return PerlicaWireCodec.decodeReply(reply, request);
  }
}
