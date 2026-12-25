import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_stickers.dart';

const _pixel = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4lxLyHwAG0AK2KKWOEgAAAABJRU5ErkJggg==';

void main() {
  test('PocketSticker validates and round-trips without paths', () {
    final sticker = PocketSticker.fromPng(
      id: 'mine-1',
      png: Uint8List.fromList(base64Decode(_pixel)),
    );
    expect(sticker.width, 1);
    expect(sticker.height, 1);
    final json = sticker.toJson();
    expect(json.keys, containsAll(<String>['id', 'png']));
    expect(json.keys, isNot(contains('path')));
    final restored = PocketSticker.fromJson(json);
    expect(restored.id, sticker.id);
    expect(restored.png, orderedEquals(sticker.png));
  });

  test('PocketSticker rejects non-PNG and unsafe IDs', () {
    expect(
      () => PocketSticker.fromPng(id: '../secret', png: Uint8List.fromList([1, 2, 3])),
      throwsFormatException,
    );
    expect(
      () => PocketSticker.fromJson(<String, Object?>{'id': 'ok', 'png': 'not-base64'}),
      throwsFormatException,
    );
  });
}
