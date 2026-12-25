import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_bridge.dart';
import 'package:luna/perlica/pocket_chat.dart';
import 'package:luna/perlica/pocket_controller.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/theme/luna_theme.dart';
import 'package:luna/widgets/liquid_glass_input_bar.dart';
import 'package:luna/widgets/luna_cute_controls.dart';

const _revision = 'synthetic-revision';
const _endpoint = 'https://retry.example.invalid/v1/chat/completions';
const _model = 'synthetic-retry-model';
const _text = '请写一条合成测试短句。\n保留  行内空格和标点！';
const _answer = '合成回复';
const _warning = '请求结果可能未确认，重试可能重复处理或计费';

typedef _Request = ({
  String revision,
  String id,
  List<Map<String, String>> messages,
  bool includeContext,
});

class _RetryBridge extends PerlicaPocketBridge {
  final requests = <_Request>[];
  final cancellations = <({String revision, String id})>[];
  final commits = <String>[];
  Completer<String>? nextReply;

  String get archive => commits.lastOrNull ?? '';
  List<Object?> get savedRows => archive.isEmpty
      ? const []
      : (jsonDecode(archive) as Map<String, dynamic>)['turns'] as List<Object?>;

  @override
  Future<Map<String, Object?>> status() async => {
    'configured': true,
    'provider': '合成服务商',
    'endpoint': _endpoint,
    'model': _model,
    'revision': _revision,
    'history': true,
    'recall': true,
    'initiative': false,
  };

  @override
  Future<PocketArchive> load(String revision) async {
    expect(revision, _revision);
    return PocketArchive(commits.length, archive);
  }

  @override
  Future<int> commit({
    required String revision,
    required int version,
    required String data,
  }) async {
    expect(revision, _revision);
    expect(version, commits.length);
    commits.add(data);
    return commits.length;
  }

  @override
  Future<String> chat({
    required String revision,
    required String id,
    required List<Map<String, String>> messages,
    bool includeContext = false,
  }) async {
    requests.add((
      revision: revision,
      id: id,
      messages: messages.map((row) => Map<String, String>.of(row)).toList(),
      includeContext: includeContext,
    ));
    final reply = nextReply;
    nextReply = null;
    return reply == null ? _answer : await reply.future;
  }

  @override
  Future<void> cancel({required String revision, required String id}) async {
    cancellations.add((revision: revision, id: id));
    // Cancellation is local: the fake can still complete or fail afterward.
  }
}

final _send = find.byKey(LiquidGlassInputBar.sendButtonKey);
final _retry = find.byKey(PocketChat.retryDraftKey);
final _confirm = find.byKey(PocketChat.confirmExternalKey);
final _cancelConfirm = find.byKey(PocketChat.cancelExternalKey);
final _cancelReply = find.byKey(PocketChat.cancelReplyKey);
final _field = find.descendant(
  of: find.byType(LiquidGlassInputBar),
  matching: find.byType(TextField),
);

TextEditingController _composer(WidgetTester tester) =>
    tester.widget<TextField>(_field).controller!;

Finder _inDialog(Finder matching) =>
    find.descendant(of: find.byType(Dialog), matching: matching);

Future<PerlicaPocketController> _controller(_RetryBridge bridge) async {
  // PocketMind's recall age uses the host clock; keep the synthetic source
  // fresh instead of letting a fixed historical fixture age out.
  final fixtureTime = DateTime.now().subtract(const Duration(minutes: 1));
  final controller = PerlicaPocketController(
    bridge: bridge,
    now: () => fixtureTime,
  );
  addTearDown(controller.dispose);
  await controller.initialize();
  expect(controller.ready, isTrue);
  return controller;
}

Future<void> _show(WidgetTester tester, PerlicaPocketController controller) async {
  await tester.pumpWidget(
    MaterialApp(
      home: LunaThemeScope(
        resolved: LunaThemeResolver.resolve(
          LunaRustBridge.appearanceConfig.value,
          platformBrightness: Brightness.light,
        ),
        child: PocketChat(controller: controller),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<PerlicaPocketController> _mount(
  WidgetTester tester,
  _RetryBridge bridge,
) async {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  final controller = await _controller(bridge);
  await _show(tester, controller);
  return controller;
}

Future<void> _close(WidgetTester tester) async {
  dismissLunaToast();
  await tester.pumpAndSettle();
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

Future<void> _enter(WidgetTester tester, String text) async {
  await tester.enterText(_field, text);
  await tester.pumpAndSettle();
}

Future<void> _selectScope(WidgetTester tester, String label) async {
  await tester.tap(find.byKey(PocketChat.sendScopeKey));
  await tester.pumpAndSettle();
  final choice = find.text(label);
  await tester.ensureVisible(choice);
  await tester.tap(choice);
  await tester.pumpAndSettle();
}

Future<void> _startPending(WidgetTester tester) async {
  await tester.tap(_confirm);
  // The typing indicator keeps scheduling frames while the bridge is pending.
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 600));
  await tester.pump();
  expect(_cancelReply, findsOneWidget);
  expect(_retry, findsNothing);
}

Future<void> _failDraft(
  WidgetTester tester,
  _RetryBridge bridge,
  String text,
) async {
  final before = bridge.requests.length;
  final failed = bridge.nextReply = Completer<String>();
  await _enter(tester, text);
  await tester.tap(_send);
  await tester.pumpAndSettle();
  expect(bridge.requests, hasLength(before));
  await _startPending(tester);
  expect(bridge.requests, hasLength(before + 1));
  failed.completeError(const PocketBridgeException('invalid_reply'));
  await tester.pumpAndSettle();
  expect(_composer(tester).text, text);
  expect(bridge.requests, hasLength(before + 1));
  dismissLunaToast();
  await tester.pumpAndSettle();
}

Future<void> _openRetry(WidgetTester tester, String text) async {
  expect(_retry, findsOneWidget);
  await tester.tap(_retry);
  await tester.pumpAndSettle();
  expect(_confirm, findsOneWidget);
  for (final detail in [_endpoint, _model, _warning]) {
    expect(_inDialog(find.textContaining(detail)), findsOneWidget);
  }
  expect(_inDialog(find.text(text)), findsOneWidget);
}

void _expectTextOnly(_Request request, String text) {
  expect(request.revision, _revision);
  expect(request.includeContext, isFalse);
  expect(request.messages, [
    {'role': 'system', 'content': isA<String>().having((s) => s, 'text', isNotEmpty)},
    {'role': 'user', 'content': text},
  ]);
}

void _expectExactResend(_Request first, _Request retry, String text) {
  _expectTextOnly(first, text);
  _expectTextOnly(retry, text);
  expect(retry.messages, first.messages);
  expect(retry.id, isNot(first.id));
}

Future<void> _tryStaleConfirm(WidgetTester tester) async {
  // Either proactively closing the dialog or refusing the remaining stale
  // action is safe. Try the action if it still actually reaches the dialog.
  final staleConfirm = _confirm.hitTestable();
  if (staleConfirm.evaluate().isNotEmpty) await tester.tap(staleConfirm);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('retry preview and cancel do not send or archive a failed draft', (
    tester,
  ) async {
    final bridge = _RetryBridge();
    final controller = await _mount(tester, bridge);
    await _failDraft(tester, bridge, _text);
    expect(controller.turns, isEmpty);
    expect(bridge.commits, isEmpty);
    await _openRetry(tester, _text);
    expect(bridge.requests, hasLength(1));

    await tester.tap(_cancelConfirm);
    await tester.pumpAndSettle();
    expect(_confirm, findsNothing);
    expect(_composer(tester).text, _text);
    expect(bridge.requests, hasLength(1));
    expect(bridge.commits, isEmpty);
    expect(controller.turns, isEmpty);
    await _close(tester);
  });

  testWidgets('only explicit retry confirmation sends once; only success archives', (
    tester,
  ) async {
    final bridge = _RetryBridge();
    final controller = await _mount(tester, bridge);
    await _failDraft(tester, bridge, _text);
    expect(controller.turns, isEmpty);
    expect(bridge.commits, isEmpty);
    await _openRetry(tester, _text);
    expect(bridge.requests, hasLength(1));

    final retried = bridge.nextReply = Completer<String>();
    await _startPending(tester);
    expect(bridge.requests, hasLength(2));
    final first = bridge.requests.first;
    final retry = bridge.requests.last;
    _expectExactResend(first, retry, _text);
    expect(_composer(tester).text, _text);
    expect(controller.turns, isEmpty);
    expect(bridge.commits, isEmpty);

    retried.complete(_answer);
    await tester.pumpAndSettle();
    expect(bridge.requests, hasLength(2));
    expect(bridge.commits, hasLength(1));
    expect(bridge.savedRows.single, containsPair('id', retry.id));
    expect(bridge.savedRows.single, containsPair('assistant', _answer));
    expect(controller.turns.single.id, retry.id);
    expect(controller.turns.single.user, _text);
    expect(_composer(tester).text, isEmpty);
    expect(_retry, findsNothing);
    await _close(tester);
  });

  testWidgets('retry of only-once text stays only once despite saved history', (
    tester,
  ) async {
    const savedText = '先写一条不同的港口场景。';
    final bridge = _RetryBridge();
    final controller = await _mount(tester, bridge);
    await _enter(tester, savedText);
    await tester.tap(_send);
    await tester.pumpAndSettle();
    await tester.tap(_confirm);
    await tester.pumpAndSettle();
    expect(bridge.savedRows.single, containsPair('user', savedText));
    final savedArchive = bridge.archive;

    await _selectScope(tester, '仅本次 · 不保存');
    await _failDraft(tester, bridge, _text);
    await _openRetry(tester, _text);
    expect(_inDialog(find.textContaining('不保存')), findsWidgets);
    expect(bridge.requests, hasLength(2));
    await tester.tap(_confirm);
    await tester.pumpAndSettle();

    expect(bridge.requests, hasLength(3));
    _expectExactResend(bridge.requests[1], bridge.requests[2], _text);
    expect(bridge.requests[2].messages.first['content'], contains('本轮是仅本次请求'));
    expect(controller.turns.map((turn) => turn.user), unorderedEquals([savedText, _text]));
    expect(controller.savedTurnCount, 1);
    expect(bridge.commits, [savedArchive]);
    expect(_composer(tester).text, isEmpty);
    expect(_retry, findsNothing);
    await _close(tester);
  });

  testWidgets('editing and restoring identical text invalidates retry, not Send', (
    tester,
  ) async {
    final bridge = _RetryBridge();
    final controller = await _mount(tester, bridge);
    await _failDraft(tester, bridge, _text);
    expect(_retry, findsOneWidget);
    await _enter(tester, '修改后的临时草稿');
    expect(_retry, findsNothing);
    await _enter(tester, _text);
    expect(_retry, findsNothing);
    expect(bridge.requests, hasLength(1));

    await tester.tap(_send);
    // Manual Send follows the normal foreground consent rules, not the retry
    // offer; if it needs authorization, explicitly confirm that normal send.
    await tester.pumpAndSettle();
    if (_confirm.evaluate().isNotEmpty) {
      expect(_inDialog(find.textContaining(_warning)), findsNothing);
      await tester.tap(_confirm);
      await tester.pumpAndSettle();
    }
    expect(bridge.requests, hasLength(2));
    _expectExactResend(bridge.requests.first, bridge.requests.last, _text);
    expect(controller.turns.single.user, _text);
    expect(bridge.commits, hasLength(1));
    await _close(tester);
  });

  testWidgets('edit undone before the next frame still revokes an open retry', (
    tester,
  ) async {
    final bridge = _RetryBridge();
    await _mount(tester, bridge);
    await _failDraft(tester, bridge, _text);
    await _openRetry(tester, _text);
    final composer = _composer(tester);
    // Simulate an edit and a revert while the modal is up. Identical final
    // text is not enough to recover authority for the earlier revision.
    composer.text = '短暂编辑';
    composer.text = _text;
    await tester.pumpAndSettle();
    await _tryStaleConfirm(tester);
    expect(bridge.requests, hasLength(1));
    expect(bridge.commits, isEmpty);
    expect(composer.text, _text);
    expect(_retry, findsNothing);
    await _close(tester);
  });

  testWidgets('background then foreground invalidates already-open retry consent', (
    tester,
  ) async {
    final bridge = _RetryBridge();
    await _mount(tester, bridge);
    await _failDraft(tester, bridge, _text);
    await _openRetry(tester, _text);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    await _tryStaleConfirm(tester);
    expect(bridge.requests, hasLength(1));
    expect(bridge.commits, isEmpty);
    expect(_composer(tester).text, _text);
    expect(_retry, findsNothing);
    await _close(tester);
  });

  testWidgets('canceling an active retry does not turn its late failure into a new offer', (
    tester,
  ) async {
    final bridge = _RetryBridge();
    final controller = await _mount(tester, bridge);
    await _failDraft(tester, bridge, _text);
    await _openRetry(tester, _text);
    final late = bridge.nextReply = Completer<String>();
    await _startPending(tester);
    expect(bridge.requests, hasLength(2));
    final id = bridge.requests.last.id;
    await tester.tap(_cancelReply);
    await tester.pumpAndSettle();
    expect(bridge.cancellations, [(revision: _revision, id: id)]);
    expect(_retry, findsNothing);

    late.completeError(const PocketBridgeException('invalid_reply'));
    await tester.pumpAndSettle();
    expect(_retry, findsNothing);
    expect(_composer(tester).text, _text);
    expect(controller.turns, isEmpty);
    expect(bridge.commits, isEmpty);
    expect(bridge.requests, hasLength(2));
    await _close(tester);
  });

  testWidgets('a replacement controller cannot inherit an open retry', (tester) async {
    final original = _RetryBridge();
    final replacement = _RetryBridge();
    await _mount(tester, original);
    final next = await _controller(replacement);
    await _failDraft(tester, original, _text);
    await _openRetry(tester, _text);

    // Different owner, deliberately identical endpoint, model and revision.
    await _show(tester, next);
    await _tryStaleConfirm(tester);
    expect(_composer(tester).text, isEmpty);
    expect(original.requests, hasLength(1));
    expect(replacement.requests, isEmpty);
    expect(original.commits, isEmpty);
    expect(replacement.commits, isEmpty);
    expect(_retry, findsNothing);

    await _enter(tester, _text);
    expect(_retry, findsNothing);
    expect(replacement.requests, isEmpty);
    await _close(tester);
  });

  testWidgets('saved-context failure never offers plain-text retry or expands archive', (
    tester,
  ) async {
    final bridge = _RetryBridge();
    final controller = await _mount(tester, bridge);
    await _enter(tester, '我在写《月港》，目标是保持人物语气克制。');
    await tester.tap(_send);
    await tester.pumpAndSettle();
    await tester.tap(_confirm);
    await tester.pumpAndSettle();
    expect(controller.savedTurnCount, 1);
    final archived = bridge.archive;

    await _selectScope(tester, '本轮带入相关记录');
    // Use the same validated relevance wording as the existing saved-context
    // UI test; the preview must contain at least one eligible source row.
    const question = '月港下一幕如何展开？';
    expect(controller.savedContextPreview(question), isNotNull);
    await _failDraft(tester, bridge, question);
    expect(bridge.requests.last.includeContext, isTrue);
    expect(bridge.requests.last.messages, hasLength(greaterThan(2)));
    expect(_retry, findsNothing);
    expect(bridge.commits, [archived]);
    expect(controller.turns, hasLength(1));
    await _close(tester);
  });
}
