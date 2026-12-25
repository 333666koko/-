import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_private_draft_banner.dart';

void main() {
  testWidgets('empty input and incomplete saved metadata show no banner', (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PocketPrivateDraftBanner(
            controller: controller,
            savedText: '无凭据的草稿',
          ),
        ),
      ),
    );
    expect(find.byKey(PocketPrivateDraftBanner.bannerKey), findsNothing);
    expect(find.text('无凭据的草稿'), findsNothing);
  });

  testWidgets('unsaved text only offers explicit keep and never auto-saves', (
    tester,
  ) async {
    final controller = TextEditingController(text: '本地未保留文字');
    var keeps = 0;
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PocketPrivateDraftBanner(
            controller: controller,
            onKeepDraft: () {
              keeps++;
            },
          ),
        ),
      ),
    );
    expect(find.text('当前输入尚未保留，不会自动保存。'), findsOneWidget);
    expect(find.text('保留草稿'), findsOneWidget);
    expect(keeps, 0);
    await tester.tap(find.byKey(PocketPrivateDraftBanner.keepKey));
    await tester.pump();
    expect(keeps, 1);
    expect(controller.text, '本地未保留文字');
  });

  testWidgets('saved copy displays restore/delete actions without exposing token', (
    tester,
  ) async {
    final controller = TextEditingController();
    var restores = 0;
    var deletes = 0;
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PocketPrivateDraftBanner(
            controller: controller,
            savedText: '仅本机显示的旧草稿',
            savedToken: 'opaque-token',
            onRestore: () {
              restores++;
              return true;
            },
            onDelete: () {
              deletes++;
            },
          ),
        ),
      ),
    );
    expect(find.text('恢复已保留草稿'), findsOneWidget);
    expect(find.text('删除已保留草稿'), findsOneWidget);
    expect(find.textContaining('旧配置模型'), findsOneWidget);
    expect(find.text('仅本机显示的旧草稿'), findsOneWidget);
    expect(find.text('opaque-token'), findsNothing);
    expect(controller.text, isEmpty);
    await tester.tap(find.byKey(PocketPrivateDraftBanner.restoreKey));
    await tester.pump();
    await tester.tap(find.byKey(PocketPrivateDraftBanner.deleteKey));
    await tester.pump();
    expect(restores, 1);
    expect(deletes, 1);
    expect(controller.text, '仅本机显示的旧草稿');
  });

  testWidgets('restore is blocked while input is non-empty and by caller guard', (
    tester,
  ) async {
    final controller = TextEditingController(text: '当前编辑');
    var restores = 0;
    var guardCalls = 0;
    addTearDown(controller.dispose);

    Widget banner() => MaterialApp(
      home: Scaffold(
        body: PocketPrivateDraftBanner(
          controller: controller,
          savedText: '保留文字',
          savedToken: 'token',
          canRestore: () {
            guardCalls++;
            return true;
          },
          onRestore: () {
            restores++;
            return true;
          },
        ),
      ),
    );

    await tester.pumpWidget(banner());
    expect(
      tester.widget<TextButton>(
        find.byKey(PocketPrivateDraftBanner.restoreKey),
      ).onPressed,
      isNull,
    );
    expect(restores, 0);
    expect(guardCalls, 0);

    controller.text = '  ';
    await tester.pump();
    expect(
      tester.widget<TextButton>(
        find.byKey(PocketPrivateDraftBanner.restoreKey),
      ).onPressed,
      isNull,
    );

    controller.clear();
    await tester.pump();
    expect(guardCalls, greaterThan(0));
    await tester.tap(find.byKey(PocketPrivateDraftBanner.restoreKey));
    await tester.pump();
    expect(restores, 1);
    expect(controller.text, '保留文字');
  });

  testWidgets('caller revision/route guard can reject restore without callback', (
    tester,
  ) async {
    final controller = TextEditingController();
    var current = false;
    var restores = 0;
    addTearDown(controller.dispose);

    Widget banner() => MaterialApp(
      home: Scaffold(
        body: PocketPrivateDraftBanner(
          controller: controller,
          savedText: '草稿',
          savedToken: 'token',
          canRestore: () => current,
          onRestore: () {
            restores++;
            return true;
          },
        ),
      ),
    );

    await tester.pumpWidget(banner());
    expect(
      tester.widget<TextButton>(
        find.byKey(PocketPrivateDraftBanner.restoreKey),
      ).onPressed,
      isNull,
    );
    current = true;
    await tester.pumpWidget(banner());
    await tester.tap(find.byKey(PocketPrivateDraftBanner.restoreKey));
    await tester.pump();
    expect(restores, 1);
  });

  testWidgets('a denied restore leaves composer and retained copy unchanged', (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PocketPrivateDraftBanner(
            controller: controller,
            savedText: '已保留文字',
            savedToken: 'token',
            onRestore: () => false,
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(PocketPrivateDraftBanner.restoreKey));
    await tester.pump();
    expect(controller.text, isEmpty);
    expect(find.text('已保留文字'), findsOneWidget);
  });

  testWidgets('pending restore rejects a changed and undone edit', (
    tester,
  ) async {
    final controller = TextEditingController();
    final approval = Completer<bool>();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PocketPrivateDraftBanner(
            controller: controller,
            savedText: '旧草稿',
            savedToken: 'old',
            onRestore: () => approval.future,
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(PocketPrivateDraftBanner.restoreKey));
    await tester.pump();
    controller.text = '编辑一下';
    controller.clear();
    approval.complete(true);
    await tester.pump();
    expect(controller.text, isEmpty);
  });

  testWidgets('pending restore rejects a replaced token or stale revision', (
    tester,
  ) async {
    final controller = TextEditingController();
    var token = 'old';
    var current = true;
    var approval = Completer<bool>();
    addTearDown(controller.dispose);
    Widget banner() => MaterialApp(
      home: Scaffold(
        body: PocketPrivateDraftBanner(
          controller: controller,
          savedText: '保留文字',
          savedToken: token,
          canRestore: () => current,
          onRestore: () => approval.future,
        ),
      ),
    );

    await tester.pumpWidget(banner());
    await tester.tap(find.byKey(PocketPrivateDraftBanner.restoreKey));
    await tester.pump();
    token = 'new';
    await tester.pumpWidget(banner());
    approval.complete(true);
    await tester.pump();
    expect(controller.text, isEmpty);

    approval = Completer<bool>();
    await tester.tap(find.byKey(PocketPrivateDraftBanner.restoreKey));
    await tester.pump();
    current = false;
    approval.complete(true);
    await tester.pump();
    expect(controller.text, isEmpty);
  });
}
