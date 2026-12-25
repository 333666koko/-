import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:luna/widgets/luna_icons.dart';

import 'pocket_photo.dart';

/// Limit the caller's read of a picked image to [pocketPhotoMaxSourceBytes] + 1
/// before giving it to this local preparation function.
const int pocketPhotoMaxSourceBytes = 10 * 1024 * 1024;
const int _maxSourceEdge = 8192;
const int _maxSourcePixels = 24 * 1024 * 1024;
const int _preferredEdge = 1536;

/// Decode the source through Flutter's mature image codec. In particular,
/// inspect the descriptor before requesting pixels, reject animated images,
/// and send only the pixels of a bounded PNG re-encode. The source bytes,
/// name, path and metadata never become an attachment or a new file.
Future<PocketPhoto> preparePocketPhoto(Uint8List input) async {
  if (input.isEmpty || input.length > pocketPhotoMaxSourceBytes ||
      !PocketPhoto.isPng(input) && !PocketPhoto.isJpeg(input)) {
    throw const FormatException('unsupported pocket photo source');
  }
  try {
    final buffer = await ui.ImmutableBuffer.fromUint8List(input);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        final width = descriptor.width;
        final height = descriptor.height;
        if (width <= 0 || height <= 0 || width > _maxSourceEdge ||
            height > _maxSourceEdge || width * height > _maxSourcePixels) {
          throw const FormatException('invalid pocket photo source dimensions');
        }
        // Request an aspect-preserving size. If noisy pixels still take too
        // many encoded bytes, retry at a smaller size rather than retaining
        // an oversized payload or falling back to the original file.
        var edge = math.min(_preferredEdge, math.max(width, height));
        while (true) {
          final scale = edge / math.max(width, height);
          final codec = await descriptor.instantiateCodec(
            targetWidth: math.max(1, (width * scale).round()),
            targetHeight: math.max(1, (height * scale).round()),
          );
          try {
            if (codec.frameCount != 1) {
              throw const FormatException('animated pocket photo');
            }
            final frame = await codec.getNextFrame();
            try {
              final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
              if (data == null) {
                throw const FormatException('pocket photo re-encode failed');
              }
              if (data.lengthInBytes <= PocketPhoto.maxBytes) {
                final photo = PocketPhoto.fromEncoded(
                  mime: 'image/png',
                  base64: base64Encode(data.buffer.asUint8List(
                    data.offsetInBytes, data.lengthInBytes,
                  )),
                );
                if (photo.width != frame.image.width || photo.height != frame.image.height) {
                  throw const FormatException('pocket photo re-encode dimensions');
                }
                return photo;
              }
            } finally {
              frame.image.dispose();
            }
          } finally {
            codec.dispose();
          }
          if (edge <= 64) break;
          edge = math.max(64, edge ~/ 2);
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  } catch (_) {
    // Do not echo native decoder exceptions, source bytes, or photo names.
    throw const FormatException('unable to prepare pocket photo');
  }
  throw const FormatException('pocket photo exceeds its limit');
}

/// Local draft preview. Tapping remove only signals the owner to remove the
/// attachment; the widget itself has neither sending nor storage authority.
/// Unlike Image.memory this does not retain decoded pixels in Flutter's shared
/// image cache. The private thumbnail is disposed on replacement/removal.
class PocketPhotoAttachmentPreview extends StatefulWidget {
  const PocketPhotoAttachmentPreview({
    super.key,
    required this.photo,
    required this.onCancel,
  });

  static const Key removeKey = Key('pocket_photo_remove');
  final PocketPhoto photo;
  final VoidCallback? onCancel;

  @override
  State<PocketPhotoAttachmentPreview> createState() => _PocketPhotoAttachmentPreviewState();
}

class _PocketPhotoAttachmentPreviewState extends State<PocketPhotoAttachmentPreview> {
  ui.Image? _image;
  int _generation = 0;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant PocketPhotoAttachmentPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.photo, oldWidget.photo)) {
      _image?.dispose();
      _image = null;
      _failed = false;
      _load();
    }
  }

  Future<void> _load() async {
    final generation = ++_generation;
    final photo = widget.photo;
    try {
      final scale = math.min(1.0, 192 / math.max(photo.width, photo.height));
      final codec = await ui.instantiateImageCodec(
        photo.bytes,
        targetWidth: math.max(1, (photo.width * scale).round()),
        targetHeight: math.max(1, (photo.height * scale).round()),
      );
      try {
        if (codec.frameCount != 1) throw const FormatException('animated photo');
        final image = (await codec.getNextFrame()).image;
        if (!mounted || generation != _generation) {
          image.dispose();
          return;
        }
        setState(() => _image = image);
      } finally {
        codec.dispose();
      }
    } catch (_) {
      if (mounted && generation == _generation) setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    _generation++;
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final foreground = colors.onSurface;
    final photo = widget.photo;
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: SizedBox.square(
              dimension: 62,
              child: _image != null
                  ? RawImage(image: _image, fit: BoxFit.contain)
                   : Center(child: LunaGlyph.photo(color: foreground)),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(_failed ? '图片预览失败' : '本机待发送图片'),
                Text('${photo.width} × ${photo.height} · ${(photo.byteLength / 1024).ceil()} KB',
                    style: Theme.of(context).textTheme.bodySmall),
              ],
            ),
          ),
          IconButton(
            key: PocketPhotoAttachmentPreview.removeKey,
            tooltip: '移除图片',
            onPressed: widget.onCancel,
             icon: const LunaGlyph.close(),
          ),
        ],
      ),
    );
  }
}
