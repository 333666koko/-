// SPDX-License-Identifier: GPL-3.0-only
import 'dart:async';
import 'dart:convert';
import 'dart:io';

const _model = 'perlica-v3';
const _port = 18765;
const _clientHeader = 'x-perlica-client';
const _clientVersion = 'luna-android-text-v1';
final _keyPattern = RegExp(r'^[A-Za-z0-9_-]{32,128}$');
final _invalidText = RegExp(
  r'[\x00-\x1F\x7F-\x9F\u061C\u200B-\u200F\u2028-\u202E\u2060-\u206F\uFEFF]',
);
final _unpairedSurrogate = RegExp(
  r'[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]',
);

bool perlicaValidKey(String text) => _keyPattern.stringMatch(text) == text;
bool perlicaHasInvalidText(String text) =>
    _invalidText.hasMatch(text) || _unpairedSurrogate.hasMatch(text);
bool perlicaSingleLine(String text, int max) =>
    text.isNotEmpty &&
    text.length <= max * 2 &&
    text.trim() == text &&
    !perlicaHasInvalidText(text) &&
    text.runes.length <= max;

/// Sends only one user-addressed turn, never UI state, history or identity.
Map<String, Object> perlicaWireRequest(String text, DateTime at) {
  if (!perlicaSingleLine(text, 1000)) throw const FormatException();
  final clock = at.toLocal();
  String pad(int number, int width) => number.toString().padLeft(width, '0');
  final offset = clock.timeZoneOffset.inMinutes;
  final sign = offset < 0 ? '-' : '+';
  final offsetHours = pad(offset.abs() ~/ 60, 2);
  final offsetMinutes = pad(offset.abs() % 60, 2);
  final time =
      '${pad(clock.year, 4)}-${pad(clock.month, 2)}-${pad(clock.day, 2)}'
      'T${pad(clock.hour, 2)}:${pad(clock.minute, 2)}:${pad(clock.second, 2)}'
      '.${pad(clock.millisecond, 3)}$sign$offsetHours:$offsetMinutes';
  return {
    'model': _model,
    'messages': [
      {'role': 'user', 'content': '小佩，$text\n\n[[LOCAL_TIME:$time]]'},
    ],
    'stream': false,
  };
}

/// Injectable interface for Flutter tests; the shipped entry uses Dart IO.
abstract interface class PerlicaTransport {
  Future<bool> probe(String key);
  Future<String> turn(String key, String text);
  void abort();
}

class LoopbackPerlicaTransport implements PerlicaTransport {
  HttpClient? _client;
  int? _lastSentMs;

  Future<Object?> _request(String key, {Map<String, Object>? payload}) async {
    if (!perlicaValidKey(key) ||
        _client != null ||
        HttpClient.enableTimelineLogging) {
      throw const FormatException();
    }
    final isProbe = payload == null;
    final uri = Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: _port,
      path: isProbe ? '/v1/models' : '/v1/chat/completions',
    );
    // New client per request: do not reuse a stale socket or redirect authorized
    // headers. Never consult system or environment proxy configuration.
    final client = HttpClient()
      ..findProxy = ((_) => 'DIRECT')
      ..autoUncompress = false
      ..connectionTimeout = const Duration(seconds: 4);
    _client = client;
    Future<Object?> exchange() async {
      final request = await client.openUrl(isProbe ? 'GET' : 'POST', uri);
      request
        ..followRedirects = false
        ..maxRedirects = 0
        ..persistentConnection = false;
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $key')
        ..set(_clientHeader, _clientVersion)
        ..set(HttpHeaders.acceptHeader, 'application/json')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (payload != null) {
        final bytes = utf8.encode(jsonEncode(payload));
        request.headers.contentType = ContentType(
          'application',
          'json',
          charset: 'utf-8',
        );
        request.contentLength = bytes.length;
        request.add(bytes);
      } else {
        request.contentLength = 0;
      }
      final response = await request.close();
      const cap = 64 * 1024;
      if (response.statusCode != HttpStatus.ok ||
          response.contentLength > cap ||
          response.headers.contentType?.mimeType != 'application/json') {
        throw const FormatException();
      }
      final bytes = <int>[];
      await for (final part in response) {
        if (part.length > cap - bytes.length) throw const FormatException();
        bytes.addAll(part);
      }
      if (response.contentLength >= 0 &&
          response.contentLength != bytes.length) {
        throw const FormatException();
      }
      final body = utf8.decode(bytes);
      if (body.contains(key)) throw const FormatException();
      return jsonDecode(body);
    }

    try {
      // Total deadline, not renewed if headers or body arrive piecemeal.
      return await exchange().timeout(Duration(seconds: isProbe ? 6 : 130));
    } catch (_) {
      // Parser/transport exceptions can contain server text or header values.
      throw const FormatException();
    } finally {
      if (identical(_client, client)) _client = null;
      client.close(force: true);
    }
  }

  @override
  Future<bool> probe(String key) async {
    final result = await _request(key);
    if (result is! Map<String, dynamic> ||
        result['object'] != 'list' ||
        result.length != 2)
      return false;
    final data = result['data'];
    return data is List &&
        data.length == 1 &&
        data.single is Map &&
        data.single['id'] == _model &&
        data.single['object'] == 'model';
  }

  @override
  Future<String> turn(String key, String text) async {
    if (!perlicaValidKey(key) || text.contains(key) || _client != null)
      throw const FormatException();
    var ms = DateTime.now().millisecondsSinceEpoch;
    final previous = _lastSentMs;
    if (previous != null && ms <= previous) {
      if (previous - ms > 1) throw const FormatException();
      ms = previous + 1;
    }
    _lastSentMs = ms;
    final result = await _request(
      key,
      payload: perlicaWireRequest(
        text,
        DateTime.fromMillisecondsSinceEpoch(ms),
      ),
    );
    if (result is! Map<String, dynamic> ||
        result['object'] != 'chat.completion' ||
        result['model'] != _model ||
        result['id'] is! String ||
        result['created'] is! int ||
        result.length != 5) {
      throw const FormatException();
    }
    final choices = result['choices'];
    if (choices is! List || choices.length != 1) throw const FormatException();
    final choice = choices.single;
    if (choice is! Map ||
        choice.length != 3 ||
        choice['index'] != 0 ||
        choice['finish_reason'] != 'stop') {
      throw const FormatException();
    }
    final message = choice['message'];
    if (message is! Map ||
        message.length != 2 ||
        message['role'] != 'assistant')
      throw const FormatException();
    final content = message['content'];
    if (content is! String || content.trim().isEmpty || content.contains(key))
      throw const FormatException();
    return content;
  }

  @override
  void abort() {
    _client?.close(force: true);
    _client = null;
    _lastSentMs = null;
  }
}
