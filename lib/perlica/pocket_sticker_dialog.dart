import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:luna/widgets/luna_cute_controls.dart';
import 'package:luna/widgets/luna_glass_motion.dart';
import 'package:luna/widgets/luna_glass_text_editor.dart';

import 'pocket_endpoint.dart';
import 'pocket_photo.dart';
import 'pocket_photo_preview.dart';
import 'pocket_stickers.dart';

/// Never copy the chat draft, sticker name, or any other field into this send.
const pocketStickerReplyText = '请回应这个表情';

enum PocketStickerAction { localOnce, saveLocally, showToPerlica }

/// Exactly the already-configured destination, not a URL inferred by the UI.
/// [epoch] is a local, single-use controller authorization token.
final class PocketStickerDestination {
  const PocketStickerDestination._(this.endpoint, this.model, this.epoch);

  final String endpoint;
  final String model;
  final String epoch;

  static PocketStickerDestination? tryCreate({
    required String endpoint,
    required String model,
    required String? epoch,
  }) {
    if (epoch == null ||
        epoch.isEmpty ||
        normalizePocketEndpoint(endpoint)?.chat.toString() != endpoint ||
        model.isEmpty ||
        model.length > 2048 ||
        model.trim() != model ||
        hasPocketUnsafeCharacters(model)) {
      return null;
    }
    return PocketStickerDestination._(endpoint, model, epoch);
  }

  bool _matches(PocketStickerDestination? current) =>
      current != null &&
      endpoint == current.endpoint &&
      model == current.model &&
      epoch == current.epoch;
}

/// A local decision carries no model authority or network payload. A network
/// decision carries the exact re-encoded photo shown in the confirmation.
final class PocketStickerDecision {
  const PocketStickerDecision._(this.action, {this.photo, this.destination});

  final PocketStickerAction action;
  final PocketPhoto? photo;
  final PocketStickerDestination? destination;
}

abstract final class PocketStickerDialogKeys {
  static const local = Key('pocket_sticker_local');
  static const save = Key('pocket_sticker_save');
  static const network = Key('pocket_sticker_network');
  static const preview = Key('pocket_sticker_network_preview');
  static const confirm = Key('pocket_sticker_network_confirm');
}

/// Returns a choice, never invokes a provider and never writes an archive.
/// The caller must still recheck ownership, foreground and save permission
/// immediately before acting. [isCurrent] is checked with neither dialog open;
/// it can include the caller's own lifecycle generation and route check.
/// [currentDestination] is also read from inside the confirmation route, so
/// it should check controller readiness/busy/config, not page visibility.
/// A network decision authorizes only [pocketStickerReplyText] with its exact
/// [PocketStickerDecision.photo], via the existing `once`/no-history path.
Future<PocketStickerDecision?> showPocketStickerDialog(
  BuildContext context, {
  required PocketSticker sticker,
  required bool canSaveLocally,
  required bool Function() isCurrent,
  required PocketStickerDestination? Function() currentDestination,
}) async {
  final owner = ModalRoute.of(context);
  bool ownerCurrent() =>
      context.mounted &&
      owner?.isCurrent != false &&
      identical(owner, ModalRoute.of(context)) &&
      isCurrent();

  if (!ownerCurrent()) return null;
  final destination = currentDestination();
  final action = await showLunaGlassPopup<PocketStickerAction>(
    context,
    builder: (dialog) {
      void choose(PocketStickerAction value) {
        if (ModalRoute.of(dialog)?.isCurrent == true) {
          Navigator.of(dialog).pop(value);
        }
      }

      return LunaGlassDialog(
        title: '发送表情',
        confirmLabel: '仅在本机显示',
        confirmKey: PocketStickerDialogKeys.local,
        onConfirm: () => choose(PocketStickerAction.localOnce),
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: 8,
          children: [
            const Text('本机选项不会把表情发给模型，小佩不会回应。'),
            if (canSaveLocally)
              OutlinedButton(
                key: PocketStickerDialogKeys.save,
                onPressed: () => choose(PocketStickerAction.saveLocally),
                child: const Text('保存到本机'),
              ),
            OutlinedButton(
              key: PocketStickerDialogKeys.network,
              onPressed: destination == null
                  ? null
                  : () => choose(PocketStickerAction.showToPerlica),
              child: const Text('让小佩看这张表情'),
            ),
            Text(
              destination == null
                  ? '当前没有可用的小佩模型配置。'
                  : '先预览，再决定是否把这张表情发给模型。',
            ),
          ],
        ),
      );
    },
  );
  if (action == null || !ownerCurrent()) return null;
  if (action == PocketStickerAction.localOnce) {
    return const PocketStickerDecision._(PocketStickerAction.localOnce);
  }
  if (action == PocketStickerAction.saveLocally) {
    return canSaveLocally
        ? const PocketStickerDecision._(PocketStickerAction.saveLocally)
        : null;
  }
  if (destination == null || !destination._matches(currentDestination())) {
    return null;
  }

  ui.Image? preview;
  try {
    final PocketPhoto photo;
    final ui.Image image;
    try {
      // Take only pixels from the owned sticker; no path, ID, file metadata,
      // or arbitrary text is admitted to the new single-photo payload.
      photo = await preparePocketPhoto(sticker.png);
      if (!ownerCurrent() || !destination._matches(currentDestination())) {
        return null;
      }
      image = await _decodeFinalPreview(photo);
      preview = image;
    } on FormatException {
      if (context.mounted && ownerCurrent()) {
        showLunaToast(context, '无法预览这张表情，未发送', isError: true);
      }
      return null;
    }

    if (!context.mounted ||
        !ownerCurrent() ||
        !destination._matches(currentDestination())) {
      return null;
    }
    final approved = await showLunaGlassPopup<bool>(
      context,
      builder: (dialog) => LunaGlassDialog(
        title: '要把这张表情发给模型吗？',
        confirmLabel: '确认仅本次发送',
        confirmKey: PocketStickerDialogKeys.confirm,
        onConfirm: () {
          if (ModalRoute.of(dialog)?.isCurrent == true) {
            Navigator.of(dialog).pop(destination._matches(currentDestination()));
          }
        },
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: 8,
          children: [
            Semantics(
              image: true,
              label: '本次将发送的表情图片',
              child: SizedBox(
                height: 120,
                child: RawImage(
                  key: PocketStickerDialogKeys.preview,
                  image: image,
                  fit: BoxFit.contain,
                ),
              ),
            ),
            Text('地址：${destination.endpoint}'),
            Text('模型：${destination.model}'),
            const Text('本次消息：$pocketStickerReplyText'),
            const Text(
              '只发送这 1 张图、上方文字和小佩角色说明，不带聊天历史，不写入本机档案。',
            ),
            const Text('本功能只接收文字回复；服务商可能留存数据并按用量计费。'),
          ],
        ),
      ),
    );
    if (approved != true ||
        !ownerCurrent() ||
        !destination._matches(currentDestination())) {
      return null;
    }
    return PocketStickerDecision._(
      PocketStickerAction.showToPerlica,
      photo: photo,
      destination: destination,
    );
  } finally {
    // The popup helper waits for the exit animation before returning.
    preview?.dispose();
  }
}

Future<ui.Image> _decodeFinalPreview(PocketPhoto photo) async {
  try {
    final codec = await ui.instantiateImageCodec(photo.bytes);
    try {
      if (codec.frameCount != 1) throw const FormatException();
      final image = (await codec.getNextFrame()).image;
      if (image.width != photo.width || image.height != photo.height) {
        image.dispose();
        throw const FormatException();
      }
      return image;
    } finally {
      codec.dispose();
    }
  } catch (_) {
    throw const FormatException('unable to preview pocket sticker');
  }
}
