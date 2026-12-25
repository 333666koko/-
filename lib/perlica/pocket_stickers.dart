import 'dart:convert';
import 'dart:typed_data';

/// A small, isolated copy of a sticker used by PocketChat.
///
/// Pocket stickers deliberately contain pixels, not a catalogue path.  The
/// bytes can therefore be put in the Pocket archive without keeping the
/// installation-wide sticker directory alive, and they are never part of a
/// provider request.  Only a static PNG first frame is admitted in this first
/// slice; animated media must remain on the ordinary Luna path.
class PocketSticker {
  PocketSticker._({
    required this.id,
    required Uint8List png,
    required this.width,
    required this.height,
  }) : png = png.asUnmodifiableView();

  static const int maxPngBytes = 64 * 1024;
  static const int maxEdge = 192;
  static const int maxIdLength = 128;

  final String id;
  final Uint8List png;
  final int width;
  final int height;

  /// A deliberately non-descriptive marker.  It may be shown to a model only
  /// after a separate, visible user choice; this class never sends it itself.
  static const localLabel = '[表情包]';

  factory PocketSticker.fromPng({required String id, required Uint8List png}) {
    if (png.length > maxPngBytes) throw const FormatException('pocket sticker exceeds its limit');
    final bytes = Uint8List.fromList(png);
    final size = _pngSize(bytes);
    _validate(id, bytes, size.$1, size.$2);
    return PocketSticker._(id: id, png: bytes, width: size.$1, height: size.$2);
  }

  /// Rehydrates one entry from the Pocket archive.  No path or external
  /// description is accepted, so an old/foreign record cannot make the UI
  /// read arbitrary files.
  factory PocketSticker.fromJson(Object? raw) {
    if (raw is! Map || raw.length != 2) throw const FormatException('invalid pocket sticker');
    final id = raw['id'];
    final encoded = raw['png'];
    if (id is! String || encoded is! String || encoded.length % 4 != 0 ||
        encoded.length > ((maxPngBytes + 2) ~/ 3) * 4) {
      throw const FormatException('invalid pocket sticker fields');
    }
    late final Uint8List bytes;
    try {
      bytes = Uint8List.fromList(base64Decode(encoded));
    } on FormatException {
      throw const FormatException('invalid pocket sticker png');
    }
    if (base64Encode(bytes) != encoded) throw const FormatException('invalid pocket sticker encoding');
    return PocketSticker.fromPng(id: id, png: bytes);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'png': base64Encode(png),
  };

  static void _validate(String id, Uint8List bytes, int width, int height) {
    if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(id) || id.length > maxIdLength) {
      throw const FormatException('invalid pocket sticker id');
    }
    if (bytes.length > maxPngBytes || width < 1 || height < 1 ||
        width > maxEdge || height > maxEdge) {
      throw const FormatException('pocket sticker exceeds its limit');
    }
  }

  static (int, int) _pngSize(Uint8List bytes) {
    if (bytes.length < 24 ||
        bytes[0] != 0x89 || bytes[1] != 0x50 || bytes[2] != 0x4e ||
        bytes[3] != 0x47 || bytes[4] != 0x0d || bytes[5] != 0x0a ||
        bytes[6] != 0x1a || bytes[7] != 0x0a ||
        bytes[12] != 0x49 || bytes[13] != 0x48 || bytes[14] != 0x44 ||
        bytes[15] != 0x52) {
      throw const FormatException('sticker is not a PNG');
    }
    int read32(int offset) => (bytes[offset] << 24) |
        (bytes[offset + 1] << 16) | (bytes[offset + 2] << 8) | bytes[offset + 3];
    final width = read32(16);
    final height = read32(20);
    if (width <= 0 || height <= 0 || read32(8) != 13) {
      throw const FormatException('invalid PNG size');
    }
    var cursor = 8;
    var hasData = false;
    while (cursor + 12 <= bytes.length) {
      final length = read32(cursor);
      final end = cursor + 12 + length;
      if (end > bytes.length) break;
      final kind = String.fromCharCodes(bytes.sublist(cursor + 4, cursor + 8));
      if (!const {'IHDR', 'IDAT', 'IEND', 'PLTE', 'tRNS', 'cHRM', 'gAMA', 'sRGB', 'pHYs'}.contains(kind)) break;
      if (cursor != 8 && kind == 'IHDR') break;
      if (kind == 'IDAT') hasData = true;
      if (kind == 'IEND') {
        if (hasData && length == 0 && end == bytes.length) return (width, height);
        break;
      }
      cursor = end;
    }
    throw const FormatException('invalid pocket sticker format');
  }
}
