import 'dart:convert';

import 'package:flutter/services.dart';

/// Dart adapter for the dedicated, fail-closed native Perlica pocket channel.
class PerlicaPocketBridge {
  PerlicaPocketBridge({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'com.luna.luna/perlica_pocket';
  static const int maxArchiveBytes = 2 * 1024 * 1024;
  static const int maxProbeModels = 100;
  final MethodChannel _channel;

  Future<Map<String, Object?>> status() => _map('status');

  Future<Map<String, Object?>> configure({
    required String provider,
    required String endpoint,
    required String model,
    required String apiKey,
    required String revision,
  }) => _map('configure', <String, Object?>{
    'provider': provider,
    'endpoint': endpoint,
    'model': model,
    'apiKey': apiKey,
    'consent': true,
    'revision': revision,
  });

  Future<Map<String, Object?>> disconnect(String revision) =>
      _map('disconnect', <String, Object?>{'revision': revision});

  Future<Map<String, Object?>> preferences({
    required String revision,
    required bool history,
    required bool recall,
    required bool initiative,
  }) => _map('preferences', <String, Object?>{
    'revision': revision,
    'history': history,
    'recall': recall,
    'initiative': initiative,
  });

  Future<Map<String, Object?>> clearHistory(String revision) =>
      _map('clearHistory', <String, Object?>{'revision': revision});

  Future<PocketArchive> load(String revision) async {
    final value = await _channel.invokeMapMethod<Object?, Object?>(
      'load',
      <String, Object?>{'revision': revision},
    );
    final version = value?['version'];
    final data = value?['data'];
    if (version is! int || version < 0 || data is! String ||
        data.length > maxArchiveBytes || utf8.encode(data).length > maxArchiveBytes) {
      throw const PocketBridgeException('invalid_reply');
    }
    return PocketArchive(version, data);
  }

  Future<int> commit({
    required String revision,
    required int version,
    required String data,
  }) async {
    if (data.length > maxArchiveBytes || utf8.encode(data).length > maxArchiveBytes) {
      throw const PocketBridgeException('archive_too_large');
    }
    final value = await _channel.invokeMapMethod<Object?, Object?>(
      'commit',
      <String, Object?>{'revision': revision, 'version': version, 'data': data},
    );
    final next = value?['version'];
    if (next is! int || next != version + 1) {
      throw const PocketBridgeException('invalid_reply');
    }
    return next;
  }

  Future<String> chat({
    required String revision,
    required String id,
    required List<Map<String, String>> messages,
    bool includeContext = false,
  }) async {
    final value = await _channel.invokeMapMethod<Object?, Object?>(
      'chat',
      <String, Object?>{
        'revision': revision,
        'id': id,
        'messages': messages,
        'includeContext': includeContext,
        'consent': true,
      },
    );
    if (value == null || value['id'] != id || value['text'] is! String) {
      throw const PocketBridgeException('invalid_reply');
    }
    return value['text']! as String;
  }

  Future<void> cancel({required String revision, required String id}) async {
    await _channel.invokeMethod<void>(
      'cancel',
      <String, Object?>{'revision': revision, 'id': id},
    );
  }

  /// A single, explicitly approved image and current question. Deliberately
  /// separate from the text bridge, so no previous attachment/history slips in.
  Future<String> chatPhoto({
    required String revision,
    required String id,
    required String system,
    required String text,
    required String mime,
    required String base64,
  }) async {
    final value = await _channel.invokeMapMethod<Object?, Object?>(
      'chatPhoto',
      <String, Object?>{
        'revision': revision, 'id': id, 'system': system, 'text': text,
        'mime': mime, 'base64': base64, 'consent': true,
      },
    );
    if (value == null || value.length != 2 || value['id'] != id ||
        value['text'] is! String || (value['text'] as String).trim().isEmpty) {
      throw const PocketBridgeException('invalid_reply');
    }
    return value['text'] as String;
  }

  Future<List<String>> discoverModels({
    required String revision,
    required String id,
    required String endpoint,
    required String apiKey,
  }) async {
    final value = await _probe('discoverModels', <String, Object?>{
      'revision': revision, 'id': id, 'endpoint': endpoint, 'apiKey': apiKey, 'consent': true,
    });
    final models = value['models'];
    if (value.length != 2 || models is! List || models.length > maxProbeModels) {
      throw const PocketBridgeException('invalid_reply');
    }
    return List<String>.unmodifiable(<String>{
      for (final Object? model in models)
        if (model is String && validProbeModel(model, apiKey: apiKey)) model,
    });
  }

  Future<bool> testModel({
    required String revision,
    required String id,
    required String endpoint,
    required String apiKey,
    required String model,
  }) async {
    final value = await _probe('testModel', <String, Object?>{
      'revision': revision, 'id': id, 'endpoint': endpoint, 'apiKey': apiKey,
      'model': model, 'consent': true,
    });
    if (value.length != 2 || value['ok'] is! bool) {
      throw const PocketBridgeException('invalid_reply');
    }
    return value['ok'] == true;
  }

  Future<void> cancelModelProbe(String id) async {
    try {
      await _channel.invokeMethod<void>('cancelModelProbe', <String, Object?>{'id': id});
    } catch (_) {
      // An old or unavailable platform is harmless: the owner drops the
      // result and the native operation (if still present) has its own deadline.
    }
  }

  Future<Map<String, Object?>> _probe(String method, Map<String, Object?> arguments) async {
    // Never propagate a plugin exception or arbitrary provider response.
    try {
      final result = await _map(method, arguments);
      if (result['id'] != arguments['id']) throw const PocketBridgeException('invalid_reply');
      return result;
    } catch (_) {
      throw const PocketBridgeException('probe_failed');
    }
  }

  static final _modelId = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9._:/-]*(?:@[0-9]{4,})?$');
  static final _privateField = RegExp(
    r'(?:^|[._:/-])(?:password|passwd|secret|credentials?|authorization|bearer|api[-_]?key|private[-_]?key|access[-_]?token)(?:$|[._:/-])',
    caseSensitive: false,
  );
  static final _credentialShape = RegExp(
    r'(?:^|[./:])(?:sk-|gsk_|gh[pousr]_|xox[baprs]-|hf_|AIza[A-Za-z0-9_-]{20,}|(?:AKIA|ASIA)[A-Z0-9]{16})|eyJ[A-Za-z0-9_-]+\.eyJ',
    caseSensitive: false,
  );
  static final _notModelId = RegExp(
    r'^(?:https?|ftp|mailto|file|data|tel):|^[0-9]+(?:\.[0-9]+){0,3}$',
    caseSensitive: false,
  );

  static bool validProbeModel(String model, {required String apiKey}) =>
      model.isNotEmpty && model.length <= 128 && _modelId.firstMatch(model)?.end == model.length &&
      !model.contains('//') && !_privateField.hasMatch(model) &&
      !_credentialShape.hasMatch(model) && !_notModelId.hasMatch(model) &&
      (apiKey.isEmpty || !model.toLowerCase().contains(apiKey.toLowerCase()));

  Future<Map<String, Object?>> _map(String method, [Object? arguments]) async {
    final value = await _channel.invokeMapMethod<Object?, Object?>(method, arguments);
    if (value == null) throw const PocketBridgeException('invalid_reply');
    final result = <String, Object?>{};
    for (final entry in value.entries) {
      if (entry.key is! String) throw const PocketBridgeException('invalid_reply');
      result[entry.key! as String] = entry.value;
    }
    return result;
  }
}

class PocketArchive {
  const PocketArchive(this.version, this.data);
  final int version;
  final String data;
}

/// Only stable, non-sensitive failure identifiers are exposed to Dart/UI.
class PocketBridgeException implements Exception {
  const PocketBridgeException(this.code);
  final String code;
  @override
  String toString() => 'PocketBridgeException($code)';
}
