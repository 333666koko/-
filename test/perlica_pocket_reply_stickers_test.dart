import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_reply_stickers.dart';

// Synthetic pixel for tests only; production must pass approved local artwork.
const _pixel = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4lxLyHwAG0AK2KKWOEgAAAABJRU5ErkJggg==';
Uint8List _png() => base64Decode(_pixel);

void main() {
  const smile = PocketReplyStickerChoice.smile;
  const cheer = PocketReplyStickerChoice.cheer;
  const nod = PocketReplyStickerChoice.nod;
  final bundle = PocketReplyStickerBundle.fromPngs({cheer: _png(), smile: _png()});

  test('prompt contains only supplied enum markers, not local identifiers or data', () {
    expect(bundle.choices, [smile, cheer]);
    expect(bundle.promptInstruction, contains(smile.marker));
    expect(bundle.promptInstruction, contains(cheer.marker));
    expect(bundle.promptInstruction, isNot(contains(nod.marker)));
    expect(bundle.promptInstruction, isNot(contains('pocket-reply-')));
    expect(bundle.promptInstruction, isNot(contains(_pixel)));
    expect(PocketReplyStickerBundle.empty.promptInstruction, isNull);
  });

  test('approved exact last-line choice binds one local PNG and preserves prose', () {
    for (final choice in bundle.choices) {
      for (final lineBreak in ['\n', '\r\n']) {
        const prose = '  我听懂了。\n慢慢来。  ';
        final parsed = bundle.parseAssistantReply('$prose$lineBreak${choice.marker}', approved: true);
        expect(parsed.text, prose);
        expect(parsed.sticker?.id, 'pocket-reply-${choice.name}');
        expect(parsed.sticker?.png, orderedEquals(_png()));
      }
    }
  });

  test('unapproved or no candidates always leaves model text unchanged', () {
    final raw = '文字回复。\n${smile.marker}';
    expect(bundle.parseAssistantReply(raw), (text: raw, sticker: null));
    expect(PocketReplyStickerBundle.empty.parseAssistantReply(raw, approved: true),
        (text: raw, sticker: null));
  });

  test('malformed, unlisted, duplicate, literal or hidden commands are text only', () {
    for (final raw in [
      '正常回复。',
      smile.marker,
      ' \t\n${smile.marker}',
      '\u200b\ufeff\n${smile.marker}',
      '正文${smile.marker}',
      '正文\n ${smile.marker}',
      '正文\n${smile.marker} ',
      '正文\n${smile.marker}\n',
      '正文\n${smile.marker}\n后文',
      '正文\n${nod.marker}',
      '正文\n[[贴纸:未知]]',
      '正文\n[[贴纸:1]]',
      '正文\n[[贴纸:../../smile.png]]',
      '正文\n[[贴纸:https://example.invalid/a.png]]',
      '正文\n[[贴纸:<img src=x>]]',
      '正文\n[[贴纸:data:image/png;base64,AA==]]',
      '正文\n[[贴纸：微笑]]',
      '正文\n[[贴纸: 微笑]]',
      '正文\n[[STICKER:微笑]]',
      '正文\n${smile.marker}\n${cheer.marker}',
      '正文\n${smile.marker}\n${smile.marker}',
      '正文\n［［贴纸：微笑］］\n${smile.marker}',
      '正文\n[贴纸:微笑]\n${smile.marker}',
      '正文\n[[GEN_IMAGE:mock]]\n${smile.marker}',
      '正文\n[[QREF:1]]\n${smile.marker}',
      '```\n正文\n${smile.marker}',
      '~~~\n正文\n${smile.marker}',
      '`正文\n${smile.marker}',
      '    示例\n${smile.marker}',
      '> 引用\n${smile.marker}',
      '![图](https://example.invalid/a.png)\n${smile.marker}',
      '<think>隐藏推理\n${smile.marker}',
      '<|analysis|>隐藏推理\n${smile.marker}',
      '<!-- hidden\n${smile.marker}',
      '<img src="remote">\n${smile.marker}',
    ]) {
      expect(bundle.parseAssistantReply(raw, approved: true), (text: raw, sticker: null),
          reason: raw);
    }
  });

  test('bundle owns a byte copy and fails closed on malformed assets', () {
    final bytes = _png();
    final source = {nod: bytes};
    final local = PocketReplyStickerBundle.fromPngs(source);
    source.clear();
    bytes.fillRange(0, bytes.length, 0);
    final parsed = local.parseAssistantReply('正文\n${nod.marker}', approved: true);
    expect(parsed.sticker?.png, orderedEquals(_png()));
    expect(() => PocketReplyStickerBundle.fromPngs({smile: Uint8List(12)}),
        throwsFormatException);
  });
}
