import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodChannel, PlatformException;

typedef PocketBackupVersion = ({String revision, int version});
typedef PocketBackupPreview = ({int schema, int turns, int stickers, int voices});
typedef PocketBackupRestoreDraft = ({PocketBackupPreview preview, String token});

enum PocketBackupAction { export, preview, restore }

class PocketBackupException implements Exception {
  const PocketBackupException({this.unconfirmed = false});

  final bool unconfirmed;
}

/// Checks UTF-16 pairs explicitly: Dart's encoder replaces lone surrogates,
/// which are not Unicode scalar values and must not silently change a password.
bool validPocketBackupPassword(String value) {
  if (value.length > 1024) return false;
  var scalars = 0;
  var bytes = 0;
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      if (++i >= value.length) return false;
      final low = value.codeUnitAt(i);
      if (low < 0xdc00 || low > 0xdfff) return false;
      bytes += 4;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      return false;
    } else {
      bytes += unit < 0x80 ? 1 : (unit < 0x800 ? 2 : 3);
    }
    if (bytes > 1024) return false;
    scalars++;
  }
  return scalars >= 8;
}

class PocketBackup {
  const PocketBackup();

  static const _channel = MethodChannel('com.luna.luna/perlica_pocket_backup');
  static const restoreTokenLifetime = Duration(seconds: 120);
  static const _restoreResponseLimit = Duration(seconds: 30);

  Future<bool> choose(PocketBackupAction action) async {
    final result = await _request(switch (action) {
      PocketBackupAction.export => 'chooseExport',
      PocketBackupAction.preview => 'choosePreview',
      PocketBackupAction.restore => 'chooseRestore',
    }, const {});
    final selected = result['selected'];
    if (result.length != 1 || selected is! bool) {
      throw const PocketBackupException();
    }
    return selected;
  }

  Future<void> discard() => _channel.invokeMethod<void>('discard', const {});

  // The UI clears its TextEditingController before handing over this buffer.
  // Ownership of the Dart bytes is transferred; they are wiped on every path.
  Future<void> export(PocketBackupVersion version, Uint8List password) async {
    try {
      final result = await _request('export', {
        'revision': version.revision,
        'version': version.version,
        'password': password,
        'consent': true,
      });
      if (result.length != 1 || result['ok'] != true) {
        throw const PocketBackupException(unconfirmed: true);
      }
    } finally {
      password.fillRange(0, password.length, 0);
    }
  }

  Future<PocketBackupPreview> preview(Uint8List password) async {
    try {
      final result = await _request('preview', {
        'password': password,
        'consent': true,
      });
      final schema = result['schema'];
      final turns = result['turns'];
      final stickers = result['stickers'];
      final voices = result['voices'];
      if (result.length != 5 ||
          result['ok'] != true ||
          schema is! int ||
          schema < 1 ||
          turns is! int ||
          turns < 0 ||
          stickers is! int ||
          stickers < 0 ||
          voices is! int ||
          voices < 0) {
        throw const PocketBackupException();
      }
      return (schema: schema, turns: turns, stickers: stickers, voices: voices);
    } finally {
      password.fillRange(0, password.length, 0);
    }
  }

  Future<PocketBackupRestoreDraft> prepareRestore(
    PocketBackupVersion version,
    Uint8List password,
  ) async {
    try {
      final result = await _request('prepareRestore', {
        'revision': version.revision,
        'version': version.version,
        'password': password,
        'consent': true,
      }).timeout(_restoreResponseLimit);
      final token = result['token'];
      final schema = result['schema'];
      final turns = result['turns'];
      final stickers = result['stickers'];
      final voices = result['voices'];
      if (result.length != 6 ||
          result['ok'] != true ||
          token is! String ||
          token.isEmpty ||
          token.length > 128 ||
          schema is! int ||
          schema < 1 ||
          schema > 2 ||
          turns is! int ||
          turns < 0 ||
          stickers is! int ||
          stickers < 0 ||
          voices is! int ||
          voices < 0) {
        throw const PocketBackupException();
      }
      return (
        preview: (schema: schema, turns: turns, stickers: stickers, voices: voices),
        token: token,
      );
    } finally {
      password.fillRange(0, password.length, 0);
    }
  }

  Future<PocketBackupVersion> commitRestore(
    PocketBackupVersion version,
    String token,
    Uint8List password,
  ) async {
    try {
      final result = await _request('commitRestore', {
        'token': token,
        'revision': version.revision,
        'version': version.version,
        'password': password,
        'consent': true,
      }).timeout(
        _restoreResponseLimit,
        onTimeout: () => throw const PocketBackupException(unconfirmed: true),
      );
      final revision = result['revision'];
      final updated = result['version'];
      if (result.length != 3 ||
          result['ok'] != true ||
          revision is! String ||
          revision.trim().isEmpty ||
          revision.length > 128 ||
          revision == version.revision ||
          updated is! int ||
          updated != version.version + 1) {
        throw const PocketBackupException(unconfirmed: true);
      }
      return (revision: revision, version: updated);
    } finally {
      password.fillRange(0, password.length, 0);
    }
  }

  static Uint8List encodePassword(String value) =>
      const Utf8Encoder().convert(value);

  Future<Map<Object?, Object?>> _request(
    String method,
    Map<String, Object> arguments,
  ) async {
    final canWrite = method == 'export' || method == 'commitRestore';
    try {
      final result = await _channel.invokeMapMethod<Object?, Object?>(
        method,
        arguments,
      );
      if (result != null) return result;
      throw const FormatException();
    } on PlatformException catch (error) {
      throw PocketBackupException(
        // Unknown responses cannot prove that a write did not start.
        unconfirmed: canWrite && error.code != 'POCKET_BACKUP_FAILED',
      );
    } catch (_) {
      throw PocketBackupException(unconfirmed: canWrite);
    }
  }
}
