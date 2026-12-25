import 'dart:convert';
import 'dart:typed_data';

/// An owned in-memory attachment. The wire contract is exactly
/// `{mime,base64,width,height}`; no file references or source metadata.
///
/// This synchronous codec validates bounded framing, canonical encoding and
/// dimensions, not compressed pixel integrity. Only supply bytes from the safe
/// encoder; selected files must be decoded and re-encoded before admission.
final class PocketPhoto {
  PocketPhoto._(this.mime, this.base64, this.width, this.height, Uint8List bytes)
      : bytes = bytes.asUnmodifiableView();

  static const int maxBytes = 1024 * 1024;
  static const int maxWireBytes = 2 * 1024 * 1024;
  static const int maxDimension = 4096;
  static const int maxPixels = maxDimension * maxDimension;
  static const int maxBase64Length = ((maxBytes + 2) ~/ 3) * 4;
  static const Set<String> supportedMimes = {'image/jpeg', 'image/png'};

  final String mime;
  final String base64;
  final int width;
  final int height;
  final Uint8List bytes;

  int get byteLength => bytes.length;
  int get wireByteLength => utf8.encode(jsonEncode(toJson())).length;

  /// Accept only a safely re-encoded in-memory payload. Dimensions are derived
  /// from the bytes, never from an external filename or claimed dimensions.
  factory PocketPhoto.fromEncoded({required String mime, required String base64}) {
    if (!supportedMimes.contains(mime) || base64.isEmpty ||
        base64.length > maxBase64Length || base64.length % 4 != 0) {
      _bad();
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(base64);
    } on FormatException {
      // Decoder errors may contain the supplied image; never propagate those.
      _bad();
    }
    if (bytes.isEmpty || bytes.length > maxBytes || base64Encode(bytes) != base64) {
      _bad();
    }
    final (width, height) = mime == 'image/png'
        ? _pngDimensions(bytes)
        : _jpegDimensions(bytes);
    _validateDimensions(width, height);
    final photo = PocketPhoto._(mime, base64, width, height, bytes);
    if (photo.wireByteLength > maxWireBytes) _bad();
    return photo;
  }

  factory PocketPhoto.fromJson(Object? raw) {
    if (raw is! Map || raw.length != 4 ||
        raw['mime'] is! String || raw['base64'] is! String ||
        raw['width'] is! int || raw['height'] is! int) {
      _bad();
    }
    final width = raw['width'] as int;
    final height = raw['height'] as int;
    _validateDimensions(width, height);
    final photo = PocketPhoto.fromEncoded(
      mime: raw['mime'] as String,
      base64: raw['base64'] as String,
    );
    if (photo.width != width || photo.height != height) _bad();
    return photo;
  }

  Map<String, Object> toJson() => <String, Object>{
    'mime': mime,
    'base64': base64,
    'width': width,
    'height': height,
  };

  static Never _bad() => throw const FormatException('invalid pocket photo');

  static void _validateDimensions(int width, int height) {
    if (width < 1 || height < 1 || width > maxDimension ||
        height > maxDimension || width * height > maxPixels) _bad();
  }

  static const _pngSignature = <int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
  static bool isPng(List<int> bytes) {
    if (bytes.length < _pngSignature.length) return false;
    for (var i = 0; i < _pngSignature.length; i++) {
      if (bytes[i] != _pngSignature[i]) return false;
    }
    return true;
  }

  static bool isJpeg(List<int> bytes) => bytes.length >= 3 &&
      bytes[0] == 0xff && bytes[1] == 0xd8 && bytes[2] == 0xff;

  static (int, int) _pngDimensions(Uint8List bytes) {
    if (!isPng(bytes) || bytes.length < 33 || _u32(bytes, 8) != 13 ||
        String.fromCharCodes(bytes.sublist(12, 16)) != 'IHDR') _bad();
    final width = _u32(bytes, 16);
    final height = _u32(bytes, 20);
    _validateDimensions(width, height);
    var cursor = 8;
    var hasData = false;
    var imageDataBytes = 0;
    var dataEnded = false;
    final bitDepth = bytes[24];
    final colorType = bytes[25];
    final validBitDepth = switch (colorType) {
      0 => const [1, 2, 4, 8, 16].contains(bitDepth),
      2 || 4 || 6 => bitDepth == 8 || bitDepth == 16,
      3 => const [1, 2, 4, 8].contains(bitDepth),
      _ => false,
    };
    if (!validBitDepth) _bad();
    final seen = <String>{};
    while (cursor + 12 <= bytes.length) {
      final length = _u32(bytes, cursor);
      final end = cursor + 12 + length;
      if (end > bytes.length) _bad();
      final kind = String.fromCharCodes(bytes.sublist(cursor + 4, cursor + 8));
      if (_crc32(bytes, cursor + 4, end - 4) != _u32(bytes, end - 4)) _bad();
      if (kind != 'IDAT' && !seen.add(kind)) _bad();
      if (hasData && kind != 'IDAT') dataEnded = true;
      switch (kind) {
        case 'IHDR':
          if (cursor != 8 || length != 13 || bytes[cursor + 18] != 0 ||
              bytes[cursor + 19] != 0 || bytes[cursor + 20] > 1) _bad();
        case 'PLTE':
          if (hasData || colorType == 0 || colorType == 4 ||
              length < 3 || length > 768 || length % 3 != 0 ||
              colorType == 3 && length ~/ 3 > (1 << bitDepth)) _bad();
        case 'tRNS':
          if (hasData || colorType == 0 && length != 2 ||
              colorType == 2 && length != 6 ||
              colorType == 3 && (!seen.contains('PLTE') || length < 1 || length > 256) ||
              colorType == 4 || colorType == 6) _bad();
        case 'sRGB':
          if (hasData || length != 1 || bytes[cursor + 8] > 3) _bad();
        case 'gAMA':
          if (hasData || length != 4) _bad();
        case 'cHRM':
          if (hasData || length != 32) _bad();
        case 'sBIT':
          if (hasData || length < 1 || length > 4) _bad();
        case 'IDAT':
          if (dataEnded || colorType == 3 && !seen.contains('PLTE')) _bad();
          hasData = true;
          imageDataBytes += length;
        case 'IEND':
          if (!hasData || imageDataBytes == 0 || length != 0 || end != bytes.length) _bad();
          return (width, height);
        default:
          // No APNG, EXIF, comments, arbitrary text, ICC profiles, or other
          // opaque metadata. Allow only bounded pixel/color-related chunks.
          _bad();
      }
      cursor = end;
    }
    _bad();
  }

  /// Walk marker framing including entropy-coded scans. Do not treat arbitrary
  /// bytes in APP segments as dimensions, and reject any trailing data after EOI.
  static (int, int) _jpegDimensions(Uint8List bytes) {
    if (!isJpeg(bytes)) _bad();
    var cursor = 2;
    var inScan = false;
    var hasScan = false;
    var hasScanData = false;
    var jfifSeen = false;
    var adobeSeen = false;
    var width = 0;
    var height = 0;
    var components = 0;
    while (cursor < bytes.length) {
      if (bytes[cursor] != 0xff) {
        if (!inScan) _bad();
        hasScanData = true;
        cursor++;
        continue;
      }
      while (cursor < bytes.length && bytes[cursor] == 0xff) {
        cursor++;
      }
      if (cursor >= bytes.length) _bad();
      final marker = bytes[cursor++];
      if (inScan && (marker == 0x00 || marker >= 0xd0 && marker <= 0xd7)) {
        if (marker == 0x00) hasScanData = true;
        continue;
      }
      if (inScan && !hasScanData) _bad();
      inScan = false;
      if (marker == 0xd9) {
        if (!hasScan || width == 0 || height == 0 || cursor != bytes.length) _bad();
        return (width, height);
      }
      if (cursor + 2 > bytes.length) _bad();
      final length = _u16(bytes, cursor);
      final end = cursor + length;
      if (length < 2 || end > bytes.length) _bad();
      switch (marker) {
        case 0xc0: // baseline
        case 0xc1: // extended sequential
        case 0xc2: // progressive
          if (width != 0 || hasScan || length < 11 || bytes[cursor + 2] != 8) _bad();
          height = _u16(bytes, cursor + 3);
          width = _u16(bytes, cursor + 5);
          components = bytes[cursor + 7];
          _validateDimensions(width, height);
          if (components != 1 && components != 3 || length != 8 + 3 * components) _bad();
        case 0xda: // start of scan
          if (width == 0 || length < 8) _bad();
          final count = bytes[cursor + 2];
          if (count < 1 || count > components || length != 6 + 2 * count) _bad();
          inScan = true;
          hasScan = true;
          hasScanData = false;
        case 0xc4: // Huffman table
        case 0xdb: // quantization table
          if (length <= 2) _bad();
        case 0xdd: // restart interval
          if (length != 4) _bad();
        case 0xe0: // canonical JFIF header only, no thumbnail
          if (hasScan || jfifSeen || length != 16 ||
              String.fromCharCodes(bytes.sublist(cursor + 2, cursor + 7)) != 'JFIF\u0000' ||
              bytes[cursor + 14] != 0 || bytes[cursor + 15] != 0) _bad();
          jfifSeen = true;
        case 0xee: // Adobe color-transform header only
          if (hasScan || adobeSeen || length != 14 ||
              String.fromCharCodes(bytes.sublist(cursor + 2, cursor + 7)) != 'Adobe') _bad();
          adobeSeen = true;
        default:
          // No EXIF, arbitrary APP records, comments, unsupported frame types,
          // or standalone markers outside a scan.
          _bad();
      }
      cursor = end;
    }
    _bad();
  }

  static int _u16(Uint8List bytes, int offset) =>
      (bytes[offset] << 8) | bytes[offset + 1];
  static int _u32(Uint8List bytes, int offset) =>
      (bytes[offset] << 24) | (bytes[offset + 1] << 16) |
      (bytes[offset + 2] << 8) | bytes[offset + 3];

  static final _crcTable = List<int>.generate(256, (index) {
    var value = index;
    for (var bit = 0; bit < 8; bit++) {
      value = (value >>> 1) ^ ((value & 1) == 0 ? 0 : 0xedb88320);
    }
    return value;
  }, growable: false);

  static int _crc32(Uint8List bytes, int start, int end) {
    var crc = 0xffffffff;
    for (var i = start; i < end; i++) {
      crc = (crc >>> 8) ^ _crcTable[(crc ^ bytes[i]) & 0xff];
    }
    return crc ^ 0xffffffff;
  }
}
