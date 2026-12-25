import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/models/luna_chat_models.dart';
import 'package:luna/perlica/pocket_photo.dart';
import 'package:luna/services/luna_photo_picker.dart';
import 'package:luna/widgets/luna_chat_feed.dart';
import 'package:luna/widgets/luna_photo_actions.dart';

const _syntheticPixel =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4lxLyHwAG0AK2'
    'KKWOEgAAAABJRU5ErkJggg==';

PocketPhoto _photo() => PocketPhoto.fromEncoded(
  mime: 'image/png',
  base64: _syntheticPixel,
);

LunaChatMessage _message(PocketPhoto photo, {String text = '🎉'}) =>
    LunaChatMessage(
      id: 'synthetic-pocket-message',
      sender: LunaMessageSender.user,
      text: text,
      inMemoryPhoto: photo,
    );

Finder get _pocketBubble =>
    find.byKey(const ValueKey('pocket-photo-synthetic-pocket-message'));

Future<void> _pumpFeed(
  WidgetTester tester,
  List<LunaChatMessage> messages,
) => tester.pumpWidget(
  MaterialApp(
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: true),
      child: child!,
    ),
    home: Scaffold(
      body: LunaChatFeed(conversationId: 'synthetic-pocket', messages: messages),
    ),
  ),
);

Future<ui.Image> _waitForPixels(WidgetTester tester) async {
  final raw = find.descendant(
    of: _pocketBubble,
    matching: find.byType(RawImage),
  );
  for (var attempt = 0; attempt < 100 && raw.evaluate().isEmpty; attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
  expect(raw, findsOneWidget);
  return tester.widget<RawImage>(raw).image!;
}

void main() {
  test('Pocket photo is preserved by copyWith, not ordinary media', () {
    final photo = _photo();
    final message = _message(photo);
    expect(message.copyWith(text: 'caption').inMemoryPhoto, same(photo));
    expect(message.photos, isEmpty);
    expect(message.hasPhotos, isFalse);
    expect(message.hasSticker, isFalse);
    expect(message.hasVoice, isFalse);
    expect(message.visualAttachmentCount, 0);
  });

  testWidgets('Pocket pixels and ordinary-size caption have no photo actions', (
    tester,
  ) async {
    final cache = PaintingBinding.instance.imageCache;
    // Earlier tests may leave an unrelated asynchronous ImageProvider decode
    // in the shared cache. Clear pending listeners before measuring this render.
    cache.clear();
    cache.clearLiveImages();
    final beforeBytes = cache.currentSizeBytes;
    final beforeLive = cache.liveImageCount;
    final message = _message(_photo());
    await _pumpFeed(tester, [message]);

    final image = await _waitForPixels(tester);
    await tester.pumpAndSettle();
    expect((image.width, image.height), (1, 1));
    expect(tester.widget<Text>(find.text(message.text)).style!.fontSize, 16.0);
    expect(find.descendant(of: _pocketBubble, matching: find.byType(Image)), findsNothing);
    expect(find.byType(LunaPhotoActions), findsNothing);
    final semantics = tester.widget<Semantics>(
      find.descendant(of: _pocketBubble, matching: find.byType(Semantics)),
    );
    expect(semantics.properties.label, '图片');
    expect(semantics.properties.image, isTrue);

    await tester.tap(_pocketBubble);
    await tester.longPress(_pocketBubble);
    await tester.pumpAndSettle();
    expect(Navigator.of(tester.element(_pocketBubble)).canPop(), isFalse);
    expect(find.byType(LunaPhotoActions), findsNothing);
    expect(cache.currentSizeBytes, beforeBytes);
    expect(cache.liveImageCount, beforeLive);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(image.debugDisposed, isTrue);
  });

  testWidgets('replacing or recalling a photo-only row releases its pixels', (
    tester,
  ) async {
    final first = _message(_photo(), text: '');
    await _pumpFeed(tester, [first]);
    final firstImage = await _waitForPixels(tester);

    await _pumpFeed(tester, [first.copyWith(text: 'caption')]);
    expect(await _waitForPixels(tester), same(firstImage));

    final replacement = _message(_photo(), text: '');
    await _pumpFeed(tester, [replacement]);
    expect(firstImage.debugDisposed, isTrue);
    final replacementImage = await _waitForPixels(tester);
    expect(replacementImage, isNot(same(firstImage)));

    await _pumpFeed(tester, [
      replacement.copyWith(recall: (text: '', atMs: 1)),
    ]);
    expect(_pocketBubble, findsNothing);
    expect(replacementImage.debugDisposed, isTrue);
    expect(find.byKey(LunaChatFeed.recalledBubbleKey(first.id)), findsOneWidget);
  });

  testWidgets('the ordinary photo row does not use the Pocket renderer', (
    tester,
  ) async {
    const ordinary = LunaChatMessage(
      id: 'ordinary',
      sender: LunaMessageSender.user,
      photos: [LunaPickedPhoto(path: '', name: 'synthetic.png')],
    );
    await _pumpFeed(tester, [ordinary]);
    expect(ordinary.hasPhotos, isTrue);
    expect(ordinary.visualAttachmentCount, 1);
    expect(find.byKey(LunaChatFeed.userBubbleKey(ordinary.id)), findsOneWidget);
    expect(find.byKey(const ValueKey('pocket-photo-ordinary')), findsNothing);
    expect(find.byType(RawImage), findsNothing);
  });
}
