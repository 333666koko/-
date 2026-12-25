import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_photo.dart';
import 'package:luna/perlica/pocket_photo_preview.dart';

List<int> _u32(int value) => [
  (value >>> 24) & 255, (value >>> 16) & 255,
  (value >>> 8) & 255, value & 255,
];

int _crc32(List<int> bytes) {
  var crc = 0xffffffff;
  for (final byte in bytes) {
    crc ^= byte;
    for (var bit = 0; bit < 8; bit++) {
      crc = (crc >>> 1) ^ ((crc & 1) == 1 ? 0xedb88320 : 0);
    }
  }
  return crc ^ 0xffffffff;
}

List<int> _chunk(String name, List<int> data) {
  final payload = [...ascii.encode(name), ...data];
  return [..._u32(data.length), ...payload, ..._u32(_crc32(payload))];
}

/// A synthetic solid-color RGB image, optionally with a source comment. It
/// never accesses an actual camera, gallery, account, role or private file.
Uint8List _png({int width = 2, int height = 1, bool metadata = false}) {
  final pixels = <int>[];
  if (width <= 4096 && height <= 8) {
    for (var y = 0; y < height; y++) {
      pixels.add(0); // scanline filter
      for (var x = 0; x < width; x++) {
        pixels.addAll([0x40, 0x80, 0xc0]);
      }
    }
  }
  return Uint8List.fromList([
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
    ..._chunk('IHDR', [..._u32(width), ..._u32(height), 8, 2, 0, 0, 0]),
    if (metadata) ..._chunk('tEXt', ascii.encode('Comment\u0000SYNTHETIC_METADATA')),
    ..._chunk('IDAT', zlib.encode(pixels)),
    ..._chunk('IEND', []),
  ]);
}

List<int> _segment(int marker, List<int> data) => [
  0xff, marker, (data.length + 2) >> 8, (data.length + 2) & 255, ...data,
];

/// Minimal single-component 1x1 baseline JPEG: one DC-zero and EOB block.
Uint8List _jpeg({bool metadata = false}) => Uint8List.fromList([
  0xff, 0xd8,
  ..._segment(0xe0, [...ascii.encode('JFIF\u0000'), 1, 1, 0, 0, 1, 0, 1, 0, 0]),
  if (metadata) ..._segment(0xe1, ascii.encode('Exif\u0000\u0000SYNTHETIC_METADATA')),
  ..._segment(0xdb, [0, ...List<int>.filled(64, 1)]),
  ..._segment(0xc0, [8, 0, 1, 0, 1, 1, 1, 0x11, 0]),
  ..._segment(0xc4, [0x00, 1, ...List<int>.filled(15, 0), 0x00]),
  ..._segment(0xc4, [0x10, 1, ...List<int>.filled(15, 0), 0x00]),
  ..._segment(0xda, [1, 1, 0, 0, 63, 0]),
  0x3f, // two zero Huffman bits, then JPEG pad bits
  0xff, 0xd9,
]);

PocketPhoto _encoded(String mime, List<int> bytes) => PocketPhoto.fromEncoded(
  mime: mime, base64: base64Encode(bytes),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('PNG and baseline JPEG have canonical four-field round trips', () {
    for (final (mime, source, width, height) in [
      ('image/png', _png(), 2, 1),
      ('image/jpeg', _jpeg(), 1, 1),
    ]) {
      final photo = _encoded(mime, source);
      final row = photo.toJson();
      expect(row.keys, ['mime', 'base64', 'width', 'height']);
      expect((photo.width, photo.height), (width, height));
      expect(photo.wireByteLength, utf8.encode(jsonEncode(row)).length);
      expect(PocketPhoto.fromJson(jsonDecode(jsonEncode(row))).toJson(), row);
      expect(photo.bytes, source);
      expect(() => photo.bytes[0] = 0, throwsUnsupportedError);
      source[0] = 0;
      expect(photo.bytes[0], isNot(0));
    }
  });

  test('rejects spoofed dimensions, unknown keys and noncanonical base64', () {
    final row = _encoded('image/png', _png()).toJson();
    for (final patch in [
      {'width': 100}, {'height': 0}, {'width': 2.0},
      {'mime': 'image/jpeg'}, {'mime': 'image/gif'},
      {'path': 'arbitrary'}, {'base64': ''},
      {'base64': 'data:image/png;base64,${row['base64']}'},
      {'base64': '${row['base64']}\n'}, {'base64': '____'},
      {'base64': '%%=='}, {'base64': 'AAAA-'},
    ]) {
      expect(() => PocketPhoto.fromJson({...row, ...patch}), throwsFormatException);
    }
    expect(() => PocketPhoto.fromJson(null), throwsFormatException);
    expect(() => PocketPhoto.fromJson({...row}..remove('height')), throwsFormatException);
  });

  test('rejects oversized data and declared or actual dimensions', () {
    expect(() => _encoded('image/png', Uint8List(PocketPhoto.maxBytes + 1)),
        throwsFormatException);
    expect(() => _encoded('image/png', _png(width: 5000)), throwsFormatException);
    final row = _encoded('image/png', _png()).toJson();
    expect(() => PocketPhoto.fromJson({...row, 'height': 4097}), throwsFormatException);
    expect(() => PocketPhoto.fromEncoded(mime: 'image/png',
        base64: 'A' * (PocketPhoto.maxBase64Length + 4)), throwsFormatException);
    final jpeg = _jpeg();
    final frame = jpeg.indexOf(0xc0);
    jpeg[frame + 4] = 0x40; // SOF height of 16385, not the claimed 1
    expect(() => _encoded('image/jpeg', jpeg), throwsFormatException);
  });

  test('strict framing rejects disguised, truncated, metadata and trailing bytes', () {
    final png = _png();
    final jpeg = _jpeg();
    final badCrc = Uint8List.fromList(png)..[32] ^= 1;
    for (final bytes in [png.sublist(0, png.length - 1), [...png, 1], badCrc,
        _png(metadata: true), jpeg]) {
      expect(() => _encoded('image/png', bytes), throwsFormatException);
    }
    for (final bytes in [jpeg.sublist(0, jpeg.length - 2), [...jpeg, 1],
        _jpeg(metadata: true), png, [0xff, 0xd8, 0xff, 0xd9]]) {
      expect(() => _encoded('image/jpeg', bytes), throwsFormatException);
    }
  });

  test('Flutter decoding strips synthetic metadata and scales a large image', () async {
    final source = _png(width: 3072, height: 2, metadata: true);
    final photo = await preparePocketPhoto(source);
    expect(photo.mime, 'image/png');
    expect((photo.width, photo.height), (1536, 1));
    expect(photo.byteLength, lessThanOrEqualTo(PocketPhoto.maxBytes));
    expect(latin1.decode(photo.bytes), isNot(contains('SYNTHETIC_METADATA')));
    expect(photo.toJson(), isNot(containsPair('path', anything)));
    expect(PocketPhoto.fromJson(photo.toJson()).toJson(), photo.toJson());
  });

  test('Flutter preparation rejects unsupported, corrupt and over-limit sources', () async {
    await expectLater(preparePocketPhoto(Uint8List.fromList(ascii.encode('GIF89a'))),
        throwsFormatException);
    await expectLater(preparePocketPhoto(_png(width: 999999)), throwsFormatException);
    await expectLater(preparePocketPhoto(Uint8List(pocketPhotoMaxSourceBytes + 1)),
        throwsFormatException);
    final source = _png();
    await expectLater(preparePocketPhoto(source.sublist(0, 20)), throwsFormatException);
  });

  testWidgets('private draft preview exposes the removable attachment', (tester) async {
    final photo = _encoded('image/png', _png());
    var removed = false;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body:
      PocketPhotoAttachmentPreview(photo: photo, onCancel: () => removed = true),
    )));
    expect(find.text('本机待发送图片'), findsOneWidget);
    await tester.tap(find.byKey(PocketPhotoAttachmentPreview.removeKey));
    expect(removed, isTrue);
    await tester.pumpWidget(const SizedBox());
  });
}
