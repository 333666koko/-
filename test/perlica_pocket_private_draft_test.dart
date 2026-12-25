import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:luna/perlica/pocket_private_draft.dart';
import 'package:luna/services/luna_rust_bridge.dart';
import 'package:luna/theme/luna_appearance.dart';
import 'package:luna/theme/luna_theme.dart';

const _channel = MethodChannel('com.luna.luna/perlica_pocket');
const _bridge = PocketPrivateDraftBridge();
const _revision = 'synthetic-revision';
const _first = '32fe350e-4042-445b-8af7-5da7e74353f6';
const _second = 'f7f72084-4c9e-4c78-b71c-36bdbfe0e5b7';
const _text = '  合成草稿🔖\n第二行\t  ';

final _unconfirmed = isA<PocketPrivateDraftException>().having(
  (error) => error.failure,
  'failure',
  PocketPrivateDraftFailure.unconfirmed,
);
final _invalid = isA<PocketPrivateDraftException>().having(
  (error) => error.failure,
  'failure',
  PocketPrivateDraftFailure.invalidArguments,
);

void _mock(Future<Object?> Function(MethodCall) handler) {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_channel, handler);
  addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
}

class _DialogHarness {
  final navigator = GlobalKey<NavigatorState>();
  bool current = true;
  final decisions = <bool>[];

  Future<void> open(
    WidgetTester tester,
    Future<bool> Function(BuildContext) action,
  ) async {
    final oldAppearance = LunaRustBridge.appearanceConfig.value;
    LunaRustBridge.appearanceConfig.value = lunaDefaultAppearance.copyWith(
      surfaceStyle: 'standard',
    );
    addTearDown(() => LunaRustBridge.appearanceConfig.value = oldAppearance);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        theme: buildLunaTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async => decisions.add(await action(context)),
              child: const Text('手动选择草稿操作'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('手动选择草稿操作'));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }
}

Future<PocketPrivateDraft> _readSyntheticDraft() async {
  _mock((call) async {
    expect(call.method, 'privateDraft');
    return {'text': _text, 'token': _first};
  });
  return (await _bridge.privateDraft(_revision))!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('exact dedicated wire methods, empty slot and token CAS', () async {
    String? saved;
    var token = '';
    final calls = <MethodCall>[];
    _mock((call) async {
      calls.add(call);
      final args = call.arguments as Map;
      switch (call.method) {
        case 'privateDraft':
          expect(args, {'revision': _revision});
          return {'text': saved ?? '', 'token': token};
        case 'savePrivateDraft':
          expect(args, {
            'revision': _revision,
            'text': _text,
            'consent': true,
            'previousToken': token,
          });
          saved = args['text'] as String;
          token = token.isEmpty ? _first : _second;
          return {'token': token};
        case 'clearPrivateDraft':
          expect(args, {'revision': _revision, 'token': args['token']});
          if (args['token'] != token) return {'cleared': false};
          saved = null;
          token = '';
          return {'cleared': true};
        default:
          throw StateError('Unexpected method');
      }
    });

    Future<String> save(String previousToken) => _bridge.savePrivateDraft(
      revision: _revision,
      text: _text,
      consent: true,
      previousToken: previousToken,
    );
    expect(await _bridge.privateDraft(_revision), isNull);
    expect(await save(''), _first);
    final draft = (await _bridge.privateDraft(_revision))!;
    expect(draft.text, _text);
    expect(draft.token, _first);
    expect(await save(draft.token), _second);
    expect(
      await _bridge.clearPrivateDraft(revision: _revision, token: draft.token),
      isFalse,
    );
    expect((await _bridge.privateDraft(_revision))?.token, _second);
    expect(
      await _bridge.clearPrivateDraft(revision: _revision, token: _second),
      isTrue,
    );
    expect(await _bridge.privateDraft(_revision), isNull);
    expect(calls.map((call) => call.method), [
      'privateDraft',
      'savePrivateDraft',
      'privateDraft',
      'savePrivateDraft',
      'clearPrivateDraft',
      'privateDraft',
      'clearPrivateDraft',
      'privateDraft',
    ]);
  });

  test('invalid consent, revision, text and token never reach native', () async {
    var calls = 0;
    _mock((_) async => calls++);
    Future<String> save({
      String text = _text,
      String previousToken = '',
      bool consent = true,
    }) => _bridge.savePrivateDraft(
      revision: _revision,
      text: text,
      consent: consent,
      previousToken: previousToken,
    );
    await expectLater(save(consent: false), throwsA(_invalid));
    await expectLater(save(text: ''), throwsA(_invalid));
    await expectLater(save(text: 'x' * 4097), throwsA(_invalid));
    await expectLater(save(text: '假\u0000草稿'), throwsA(_invalid));
    await expectLater(
      save(text: String.fromCharCode(0xd800)),
      throwsA(_invalid),
    );
    await expectLater(save(previousToken: ' padded '), throwsA(_invalid));
    await expectLater(_bridge.privateDraft(' '), throwsA(_invalid));
    await expectLater(
      _bridge.clearPrivateDraft(revision: _revision, token: ''),
      throwsA(_invalid),
    );
    expect(calls, 0);
  });

  test('only exact, typed native replies can count as success', () async {
    Object? reply;
    _mock((_) async => reply);
    for (final malformed in [
      null,
      [],
      {'text': null, 'token': null},
      {'text': '', 'token': _first},
      {'text': _text, 'token': ''},
      {'text': _text, 'token': _first, 'extra': true},
      {'text': '字' * 4097, 'token': _first},
    ]) {
      reply = malformed;
      await expectLater(_bridge.privateDraft(_revision), throwsA(_unconfirmed));
    }
    reply = {'token': _first};
    await expectLater(
      _bridge.savePrivateDraft(
        revision: _revision,
        text: _text,
        consent: true,
        previousToken: _first,
      ),
      throwsA(_unconfirmed),
    );
    reply = {'cleared': 'true'};
    await expectLater(
      _bridge.clearPrivateDraft(revision: _revision, token: _first),
      throwsA(_unconfirmed),
    );
  });

  test('CAS conflict / I/O failure is sanitized and not retried', () async {
    final methods = <String>[];
    _mock((call) async {
      methods.add(call.method);
      throw PlatformException(code: 'POCKET_STALE', message: _text);
    });
    await expectLater(
      _bridge.savePrivateDraft(
        revision: _revision,
        text: _text,
        consent: true,
        previousToken: _first,
      ),
      throwsA(
        _unconfirmed.having(
          (error) => error.toString(),
          'safe string',
          isNot(contains(_text)),
        ),
      ),
    );
    expect(methods, ['savePrivateDraft']);
  });

  test('missing channel is unavailable rather than an empty draft', () async {
    _mock((_) async => throw MissingPluginException(_text));
    await expectLater(
      _bridge.privateDraft(_revision),
      throwsA(
        isA<PocketPrivateDraftException>().having(
          (error) => error.failure,
          'failure',
          PocketPrivateDraftFailure.unavailable,
        ),
      ),
    );
  });

  testWidgets('save discloses local encrypted text only and replacement', (
    tester,
  ) async {
    final harness = _DialogHarness();
    await harness.open(
      tester,
      (context) => showPocketPrivateDraftSaveDialog(
        context,
        isCurrent: () => harness.current,
        replacing: true,
      ),
    );
    expect(find.textContaining('本机加密'), findsOneWidget);
    expect(find.textContaining('不上传'), findsOneWidget);
    expect(find.textContaining('不保留引用、图片、语音'), findsOneWidget);
    expect(find.text('替换并加密保留'), findsOneWidget);
    expect(harness.decisions, isEmpty);
    await harness.tap(tester, find.byKey(PocketPrivateDraftDialogKeys.save));
    expect(harness.decisions, [true]);
  });

  testWidgets('restore previews text and requires explicit replacement', (
    tester,
  ) async {
    final draft = await _readSyntheticDraft();
    final harness = _DialogHarness();
    await harness.open(
      tester,
      (context) => showPocketPrivateDraftRestoreDialog(
        context,
        draft: draft,
        hasCurrentEdit: true,
        isCurrent: () => harness.current,
      ),
    );
    expect(find.text(_text), findsOneWidget);
    expect(find.text(_first), findsNothing);
    expect(find.textContaining('不会发送'), findsOneWidget);
    expect(find.text('替换输入框文字'), findsOneWidget);
    expect(harness.decisions, isEmpty);
    await harness.tap(tester, find.text('替换输入框文字'));
    expect(harness.decisions, [true]);
  });

  testWidgets('restore rejects a changed edit or configuration snapshot', (
    tester,
  ) async {
    final draft = await _readSyntheticDraft();
    final harness = _DialogHarness();
    await harness.open(
      tester,
      (context) => showPocketPrivateDraftRestoreDialog(
        context,
        draft: draft,
        hasCurrentEdit: false,
        isCurrent: () => harness.current,
      ),
    );
    harness.current = false;
    await harness.tap(tester, find.text('放回输入框'));
    expect(harness.decisions, [false]);
  });

  testWidgets('background then resume invalidates and hides old preview', (
    tester,
  ) async {
    final draft = await _readSyntheticDraft();
    final harness = _DialogHarness();
    await harness.open(
      tester,
      (context) => showPocketPrivateDraftRestoreDialog(
        context,
        draft: draft,
        hasCurrentEdit: false,
        isCurrent: () => harness.current,
      ),
    );
    expect(find.byKey(PocketPrivateDraftDialogKeys.preview), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.byKey(PocketPrivateDraftDialogKeys.preview), findsNothing);
    expect(find.textContaining('操作已失效'), findsOneWidget);
    await harness.tap(tester, find.text('取消'));
    expect(harness.decisions, [false]);
  });

  testWidgets('covering route invalidates a deletion even after returning', (
    tester,
  ) async {
    final harness = _DialogHarness();
    await harness.open(
      tester,
      (context) => showPocketPrivateDraftDeleteDialog(
        context,
        isCurrent: () => harness.current,
      ),
    );
    expect(find.textContaining('不会清空当前输入框'), findsOneWidget);
    final covering = harness.navigator.currentState!.push<void>(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('合成覆盖路由')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('合成覆盖路由'), findsOneWidget);
    harness.navigator.currentState!.pop();
    await tester.pumpAndSettle();
    await covering;
    expect(find.textContaining('操作已失效'), findsOneWidget);
    await harness.tap(tester, find.text('取消'));
    expect(harness.decisions, [false]);
  });
}
