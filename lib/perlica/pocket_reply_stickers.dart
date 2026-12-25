import 'dart:typed_data';

import 'pocket_stickers.dart';

/// Model-visible labels are fixed, non-personal display categories. Neither
/// catalogue IDs nor descriptions are part of the reply protocol.
enum PocketReplyStickerChoice {
  smile('微笑'),
  cheer('加油'),
  nod('点头');

  const PocketReplyStickerChoice(this.label);

  final String label;
  String get marker => '[[贴纸:$label]]';
}

/// One immutable set of local, explicitly approved static assets. Callers
/// supply curated artwork, never user/role catalogue bytes or provider data.
/// Having a bundle available does not grant permission to use it in a send.
final class PocketReplyStickerBundle {
  const PocketReplyStickerBundle._(this._stickers);

  static const empty = PocketReplyStickerBundle._({});

  /// Copies caller-owned bytes into bounded static PNGs. A broken asset makes
  /// construction fail; there is no file, network, or catalogue fallback.
  factory PocketReplyStickerBundle.fromPngs(
    Map<PocketReplyStickerChoice, Uint8List> pngs,
  ) {
    if (pngs.isEmpty) return empty;
    return PocketReplyStickerBundle._(Map.unmodifiable({
      for (final choice in PocketReplyStickerChoice.values)
        if (pngs[choice] case final png?)
          choice: PocketSticker.fromPng(id: 'pocket-reply-${choice.name}', png: png),
    }));
  }

  final Map<PocketReplyStickerChoice, PocketSticker> _stickers;

  bool get isEmpty => _stickers.isEmpty;
  List<PocketReplyStickerChoice> get choices => List.unmodifiable(_stickers.keys);

  /// A system-prompt addition, used only after the current send is approved.
  /// Keep the approved user question unchanged. This text has no asset data.
  String? get promptInstruction {
    if (isEmpty) return null;
    final markers = _stickers.keys.map((choice) => choice.marker).join('、');
    return '先正常用文字回复。若本轮适合配一张贴纸，只可在回复最后另起一行，'
        '原样写以下一个标记：$markers。没有合适选项就只用文字。'
        '不要在正文、代码或引用里写贴纸标记，不要返回媒体链接、图片数据或 HTML。';
  }

  static final _literalContext = RegExp(r'(?:^|[\r\n])(?:[ \t]*>| {4}|\t)');
  static final _competingMarker = RegExp(r'[\[［【]{2}|[\[［【][ \t]*贴纸[ \t]*[:：]');
  static final _onlyInvisible = RegExp(r'^[\s\u0000-\u0020\u007f-\u009f\u00ad\u034f\u061c\u180e\u200b-\u200f\u202a-\u202e\u2060-\u206f\ufe00-\ufe0f\ufeff]*$');

  /// Consumes one exact, standalone final marker from an approved assistant
  /// reply only. Both LF and CRLF separators work. No leading/trailing space,
  /// terminal newline, spelling aliases, duplicated/competing tags, code,
  /// quote, HTML or marker-only reply activates a sticker. For ambiguity or
  /// a non-member choice, return the *original* string and no media. The
  /// caller must render fallback strings as plain text, never as markup.
  ({String text, PocketSticker? sticker}) parseAssistantReply(
    String raw, {
    bool approved = false,
  }) {
    final textOnly = (text: raw, sticker: null);
    if (!approved || isEmpty) return textOnly;

    final separator = raw.lastIndexOf('\n');
    if (separator < 1) return textOnly;
    final lastLine = raw.substring(separator + 1);
    for (final entry in _stickers.entries) {
      if (lastLine != entry.key.marker) continue;
      final end = raw.codeUnitAt(separator - 1) == 0x0d ? separator - 1 : separator;
      final prose = raw.substring(0, end);
      if (_onlyInvisible.hasMatch(prose.trim()) || _competingMarker.hasMatch(prose) ||
          prose.contains('`') || prose.contains('~~~') || prose.contains('![') ||
          prose.contains('<') || _literalContext.hasMatch(prose)) return textOnly;
      return (text: prose, sticker: entry.value);
    }
    return textOnly;
  }
}
